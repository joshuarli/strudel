import CryptoKit
import EngineModel
import Foundation
import SmolVMSDK

/// The image metadata contract understood by the Engine layer.
///
/// smolvm's VMM (`libkrun`) does not expose an image-store ABI. Its Rust
/// embedded API pulls images through the native Swift SDK. Docker archive
/// ingestion remains state-rooted Swift code so metadata stays available across
/// a daemon restart and never depends on a host-level OCI framework.
public actor EngineImageStore {
    public static let metadataFileName = "images.json"

    private let stateRoot: URL
    private let nativeRuntime: SmolVMRuntime?
    private var imageCatalog: SmolVMMachine?
    private static let imageCatalogName = "strudel-image-catalog"

    /// Creates the state-rooted native image metadata store.
    ///
    /// `stateRoot` is deliberately required at this boundary. `nativeRuntime`
    /// is shared with the container runtime and exposes smolvm's in-guest image
    /// store; callers that intentionally omit it get a typed unavailable error
    /// for uncached registry pulls rather than a framework or CLI fallback.
    public init(stateRoot: URL, nativeRuntime: SmolVMRuntime? = nil) {
        self.stateRoot = stateRoot
        self.nativeRuntime = nativeRuntime
    }

    /// Returns a locally available image, if any.
    public func image(for reference: ImageReference) async throws -> ImageRecord? {
        let reference = reference.canonicalDockerReference()
        return try loadState()
            .first(where: { $0.record.reference == reference })?
            .record
    }

    public func pull(_ reference: ImageReference) async throws -> ImageRecord {
        let reference = reference.canonicalDockerReference()
        if let cached = try loadState().first(where: { $0.record.reference == reference }) {
            return cached.record
        }
        let catalog = try await imageCatalogMachine()
        let nativeImage = try await Task.detached {
            try catalog.pullImage(reference.rawValue)
        }.value
        guard nativeImage.os == "linux", nativeImage.architecture == "arm64" else {
            throw EngineImageStoreError.archiveUnsupportedPlatform(
                os: nativeImage.os,
                architecture: nativeImage.architecture
            )
        }

        let stored = StoredImage(
            record: ImageRecord(
                reference: reference,
                digest: nativeImage.digest,
                architecture: .arm64,
                createdAt: Self.parseNativeTimestamp(nativeImage.created) ?? Date()
            ),
            mediaType: "application/vnd.oci.image.manifest.v1+json",
            descriptorSize: Int64(clamping: nativeImage.size),
            layerDigests: nativeImage.layers,
            nativeSource: reference.rawValue,
            configuration: EngineImageConfiguration(
                entrypoint: nativeImage.entrypoint,
                command: nativeImage.cmd,
                environment: nativeImage.env,
                workingDirectory: nativeImage.workdir,
                user: nativeImage.user
            )
        )
        var state = try loadState()
        state.removeAll { $0.record.reference == reference }
        state.append(stored)
        try saveState(state)
        return stored.record
    }

    public func list() async throws -> [ImageRecord] {
        try loadState().map(\.record)
    }

    public func delete(_ reference: ImageReference) async throws {
        let reference = reference.canonicalDockerReference()
        var state = try loadState()
        let before = state.count
        state.removeAll { $0.record.reference == reference }
        guard state.count != before else {
            throw EngineImageStoreError.imageNotFound(reference)
        }
        try saveState(state)
    }

    public func tag(existing: ImageReference, as newReference: ImageReference) async throws -> ImageRecord {
        let existing = existing.canonicalDockerReference()
        let destination = newReference.canonicalDockerReference()
        var state = try loadState()
        guard let source = state.first(where: { $0.record.reference == existing }) else {
            throw EngineImageStoreError.imageNotFound(existing)
        }

        state.removeAll { $0.record.reference == destination }
        let tagged = StoredImage(
            record: ImageRecord(
                reference: destination,
                digest: source.record.digest,
                architecture: source.record.architecture,
                createdAt: source.record.createdAt
            ),
            mediaType: source.mediaType,
            descriptorSize: source.descriptorSize,
            layerDigests: source.layerDigests,
            nativeSource: source.nativeSource,
            configuration: source.configuration
        )
        state.append(tagged)
        try saveState(state)
        return tagged.record
    }

    public func metadata(for reference: ImageReference) async throws -> EngineImageMetadata {
        let reference = reference.canonicalDockerReference()
        guard let image = try loadState().first(where: { $0.record.reference == reference }) else {
            throw EngineImageStoreError.imageNotFound(reference)
        }
        return image.metadata
    }

    public func metadataList() async throws -> [EngineImageMetadata] {
        try loadState().map(\.metadata)
    }

    public func configuration(for reference: ImageReference) async throws -> EngineImageConfiguration {
        let reference = reference.canonicalDockerReference()
        guard let image = try loadState().first(where: { $0.record.reference == reference }) else {
            throw EngineImageStoreError.imageNotFound(reference)
        }
        return image.configuration
    }

    /// Returns the source handed to smolvm when a Docker container is started.
    /// Registry-backed records use their canonical Docker reference. Imported
    /// and built records instead retain a private Docker archive whose path is
    /// understood by smolvm's local-image loader; this keeps `docker load` and
    /// `docker compose up --build` independent of a registry push.
    public func runtimeReference(for reference: ImageReference) async throws -> ImageReference {
        let reference = reference.canonicalDockerReference()
        guard let image = try loadState().first(where: { $0.record.reference == reference }) else {
            throw EngineImageStoreError.imageNotFound(reference)
        }
        return ImageReference(image.nativeSource ?? image.record.reference.rawValue)
    }

    /// Imports an OCI image layout tar into the state-rooted metadata store.
    ///
    /// This is intentionally a native Swift archive reader. It accepts regular
    /// files and directories, rejects links and traversal paths, and does not
    /// invoke `tar`, `smolvm`, or another host executable. The extracted OCI
    /// bytes are retained below `images/` so a future native runtime bridge can
    /// consume the same content-addressed layout.
    public func importOCIArchive(
        at archive: URL,
        as reference: ImageReference
    ) async throws -> ImageRecord {
        try validateArchiveURL(archive)
        let entries = try TarArchive.read(archive)
        guard let indexData = entries["index.json"] else {
            throw EngineImageStoreError.archiveContainsNoImage
        }
        let index = try decode(OCIIndex.self, from: indexData)
        guard let descriptor = selectImageDescriptor(index.manifests) else {
            throw EngineImageStoreError.archiveContainsNoImage
        }
        try validateDigest(descriptor.digest)
        let manifestPath = "blobs/sha256/" + digestHex(descriptor.digest)
        guard let manifestData = entries[manifestPath] else {
            throw EngineImageStoreError.archiveContainsRejectedPaths([manifestPath])
        }
        let manifest = try decode(OCIManifest.self, from: manifestData)
        try validateDigest(manifest.config.digest)
        for layer in manifest.layers {
            try validateDigest(layer.digest)
        }
        guard let configPath = blobPath(manifest.config.digest),
              let configData = entries[configPath] else {
            throw EngineImageStoreError.archiveContainsNoImage
        }
        let config = try decode(OCIImageConfiguration.self, from: configData)
        try validatePlatform(os: config.os, architecture: config.architecture)

        let target = reference.canonicalDockerReference()
        let image = StoredImage(
            record: ImageRecord(reference: target, digest: descriptor.digest, architecture: .arm64),
            mediaType: manifest.mediaType ?? "application/vnd.oci.image.manifest.v1+json",
            descriptorSize: descriptor.size,
            layerDigests: manifest.layers.map(\.digest),
            nativeSource: nil,
            configuration: config.engineConfiguration
        )
        try persistArchive(entries, image: image)
        return image.record
    }

    /// Imports Docker's `docker save` tar format without a host archive/OCI
    /// framework. Layer bytes remain opaque; their digest and
    /// compression media type are derived from the exact archive members.
    public func importDockerArchive(at archive: URL) async throws -> [ImageRecord] {
        try validateArchiveURL(archive)
        let entries = try TarArchive.read(archive)
        guard let manifestData = entries["manifest.json"] else {
            throw EngineImageStoreError.archiveContainsNoImage
        }
        let manifests = try decode([DockerSaveManifest].self, from: manifestData)
        guard !manifests.isEmpty else {
            throw EngineImageStoreError.archiveContainsNoImage
        }

        var state = try loadState()
        var records: [ImageRecord] = []
        var firstStoredImage: StoredImage?
        let nativeSource = try persistDockerArchiveSource(archive)
        for saved in manifests {
            guard let configData = entries[saved.config] else {
                throw EngineImageStoreError.archiveContainsNoImage
            }
            let config = try decode(OCIImageConfiguration.self, from: configData)
            try validatePlatform(os: config.os, architecture: config.architecture)

            var layers: [OCIDescriptor] = []
            for layerName in saved.layers {
                guard let layerData = entries[layerName] else {
                    throw EngineImageStoreError.archiveContainsNoImage
                }
                layers.append(OCIDescriptor(
                    mediaType: layerData.starts(with: [0x1f, 0x8b])
                        ? "application/vnd.oci.image.layer.v1.tar+gzip"
                        : "application/vnd.oci.image.layer.v1.tar",
                    digest: sha256(layerData),
                    size: Int64(layerData.count)
                ))
            }

            let configDescriptor = OCIDescriptor(
                mediaType: "application/vnd.oci.image.config.v1+json",
                digest: sha256(configData),
                size: Int64(configData.count)
            )
            let manifest = OCIManifest(
                mediaType: "application/vnd.oci.image.manifest.v1+json",
                config: configDescriptor,
                layers: layers
            )
            let manifestData = try JSONEncoder().encode(manifest)
            let digest = sha256(manifestData)
            let references: [ImageReference] = saved.repoTags.isEmpty
                ? [ImageReference("untagged@" + digest).canonicalDockerReference()]
                : saved.repoTags.map { ImageReference($0).canonicalDockerReference() }

            let storedMetadata = StoredImage(
                record: ImageRecord(
                    reference: references[0],
                    digest: digest,
                    architecture: .arm64
                ),
                mediaType: manifest.mediaType ?? "application/vnd.oci.image.manifest.v1+json",
                descriptorSize: Int64(manifestData.count),
                layerDigests: layers.map(\.digest),
                nativeSource: nativeSource,
                configuration: config.engineConfiguration
            )
            firstStoredImage = firstStoredImage ?? storedMetadata
            state.removeAll { candidate in
                references.contains(where: { $0 == candidate.record.reference })
            }
            for (index, imageReference) in references.enumerated() {
                let record = index == 0 ? storedMetadata : StoredImage(
                    record: ImageRecord(
                        reference: imageReference,
                        digest: digest,
                        architecture: .arm64,
                        createdAt: storedMetadata.record.createdAt
                    ),
                    mediaType: storedMetadata.mediaType,
                    descriptorSize: storedMetadata.descriptorSize,
                    layerDigests: storedMetadata.layerDigests,
                    nativeSource: storedMetadata.nativeSource,
                    configuration: storedMetadata.configuration
                )
                state.append(record)
                records.append(record.record)
            }
        }
        try saveState(state)
        if let firstStoredImage {
            // Keep parsed members for Docker API metadata. The complete Docker
            // archive is also retained separately as `nativeSource`, so smolvm
            // can assemble the same local image without a registry pull.
            try persistArchive(entries, image: firstStoredImage)
        }
        return records
    }

    private func persistArchive(_ entries: [String: Data], image: StoredImage) throws {
        var state = try loadState()
        state.removeAll { $0.record.reference == image.record.reference }
        state.append(image)
        try saveState(state)

        let imageRoot = stateRoot
            .appendingPathComponent("images", isDirectory: true)
            .appendingPathComponent(digestHex(image.record.digest ?? UUID().uuidString), isDirectory: true)
        try FileManager.default.createDirectory(at: imageRoot, withIntermediateDirectories: true)
        for (path, data) in entries {
            let destination = imageRoot.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: destination, options: .atomic)
        }
    }

    private func persistDockerArchiveSource(_ archive: URL) throws -> String {
        try ensureStateRoot()
        let directory = stateRoot.appendingPathComponent("native-archives", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory
            .appendingPathComponent(UUID().uuidString.lowercased())
            .appendingPathExtension("tar")
        try FileManager.default.copyItem(at: archive, to: destination)
        return destination.path
    }

    private func loadState() throws -> [StoredImage] {
        try ensureStateRoot()
        let url = stateRoot.appendingPathComponent(Self.metadataFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([StoredImage].self, from: Data(contentsOf: url))
    }

    private func saveState(_ state: [StoredImage]) throws {
        try ensureStateRoot()
        let url = stateRoot.appendingPathComponent(Self.metadataFileName)
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    private func ensureStateRoot() throws {
        guard stateRoot.isFileURL, stateRoot.host == nil, stateRoot.path.hasPrefix("/") else {
            throw EngineImageStoreError.invalidStateRoot
        }
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
    }

    private func validateArchiveURL(_ archive: URL) throws {
        guard archive.isFileURL, archive.host == nil, archive.path.hasPrefix("/"),
              FileManager.default.isReadableFile(atPath: archive.path) else {
            throw EngineImageStoreError.invalidArchiveURL
        }
    }

    private func validatePlatform(os: String, architecture: String) throws {
        guard os == "linux", architecture == "arm64" else {
            throw EngineImageStoreError.archiveUnsupportedPlatform(os: os, architecture: architecture)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw EngineImageStoreError.archiveMalformed(error.localizedDescription)
        }
    }

    private func sha256(_ data: Data) -> String {
        let hexadecimal = SHA256.hash(data: data).map { byte in
            let value = String(Int(byte), radix: 16)
            return String(repeating: "0", count: max(0, 2 - value.count)) + value
        }.joined()
        return "sha256:" + hexadecimal
    }

    private func digestHex(_ digest: String) -> String {
        digest.hasPrefix("sha256:") ? String(digest.dropFirst("sha256:".count)) : digest
    }

    private func blobPath(_ digest: String) -> String? {
        guard isSHA256Digest(digest) else { return nil }
        return "blobs/sha256/" + digestHex(digest)
    }

    private func validateDigest(_ digest: String) throws {
        guard isSHA256Digest(digest) else {
            throw EngineImageStoreError.archiveMalformed("unsupported OCI digest")
        }
    }

    private func isSHA256Digest(_ digest: String) -> Bool {
        let hex = digest.dropFirst("sha256:".count)
        return digest.hasPrefix("sha256:") && hex.count == 64 &&
            hex.allSatisfy { $0.isHexDigit }
    }

    private func selectImageDescriptor(_ descriptors: [OCIDescriptor]) -> OCIDescriptor? {
        descriptors.first(where: { $0.platform?.os == "linux" && $0.platform?.architecture == "arm64" })
            ?? descriptors.first
    }

    private func imageCatalogMachine() async throws -> SmolVMMachine {
        if let imageCatalog {
            return imageCatalog
        }
        guard let nativeRuntime else {
            throw EngineImageStoreError.nativeSDKUnavailable
        }
        let catalog = try await Task.detached {
            let machine = try nativeRuntime.openOrCreateMachine(
                SmolVMMachineSpecification(
                    name: Self.imageCatalogName,
                    image: nil,
                    resources: SmolVMResources(cpus: 2, memoryMiB: 1_024, network: true)
                )
            )
            try machine.start()
            return machine
        }.value
        imageCatalog = catalog
        return catalog
    }

    private static func parseNativeTimestamp(_ rawValue: String?) -> Date? {
        guard let rawValue else { return nil }
        return ISO8601DateFormatter().date(from: rawValue)
    }
}

public enum EngineImageStoreError: Error, Equatable, Sendable {
    case invalidStateRoot
    case invalidArchiveURL
    case archiveContainsRejectedPaths([String])
    case archiveContainsNoImage
    case archiveUnsupportedPlatform(os: String, architecture: String)
    case archiveMalformed(String)
    case imageNotFound(ImageReference)
    case nativeSDKUnavailable
    case unsupportedOperation(String)
}

public struct EngineImageMetadata: Sendable, Equatable {
    public let record: ImageRecord
    public let mediaType: String
    public let descriptorSize: Int64
    public let layerDigests: [String]

    public init(record: ImageRecord, mediaType: String, descriptorSize: Int64, layerDigests: [String]) {
        self.record = record
        self.mediaType = mediaType
        self.descriptorSize = descriptorSize
        self.layerDigests = layerDigests
    }
}

public struct EngineImageConfiguration: Codable, Sendable, Equatable {
    public let entrypoint: [String]
    public let command: [String]
    public let environment: [String]
    public let workingDirectory: String?
    public let user: String?

    public init(
        entrypoint: [String],
        command: [String],
        environment: [String],
        workingDirectory: String?,
        user: String?
    ) {
        self.entrypoint = entrypoint
        self.command = command
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.user = user
    }
}

private struct StoredImage: Codable, Sendable {
    let record: ImageRecord
    let mediaType: String
    let descriptorSize: Int64
    let layerDigests: [String]
    /// Nil for metadata-only OCI layouts; otherwise an absolute `docker save`
    /// archive retained under the Engine state root for smolvm's local loader.
    let nativeSource: String?
    let configuration: EngineImageConfiguration

    var metadata: EngineImageMetadata {
        EngineImageMetadata(
            record: record,
            mediaType: mediaType,
            descriptorSize: descriptorSize,
            layerDigests: layerDigests
        )
    }
}

private struct DockerSaveManifest: Decodable {
    let config: String
    let repoTags: [String]
    let layers: [String]

    enum CodingKeys: String, CodingKey {
        case config = "Config"
        case repoTags = "RepoTags"
        case layers = "Layers"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        config = try values.decode(String.self, forKey: .config)
        repoTags = try values.decodeIfPresent([String].self, forKey: .repoTags) ?? []
        layers = try values.decode([String].self, forKey: .layers)
    }
}

private struct OCIIndex: Decodable {
    let manifests: [OCIDescriptor]
}

private struct OCIManifest: Codable {
    let mediaType: String?
    let config: OCIDescriptor
    let layers: [OCIDescriptor]
}

private struct OCIDescriptor: Codable {
    let mediaType: String
    let digest: String
    let size: Int64
    let platform: OCIPlatform?

    init(mediaType: String, digest: String, size: Int64, platform: OCIPlatform? = nil) {
        self.mediaType = mediaType
        self.digest = digest
        self.size = size
        self.platform = platform
    }
}

private struct OCIPlatform: Codable {
    let architecture: String?
    let os: String?
}

private struct OCIImageConfiguration: Decodable {
    let architecture: String
    let os: String
    let config: OCIImageConfig?

    var engineConfiguration: EngineImageConfiguration {
        EngineImageConfiguration(
            entrypoint: config?.entrypoint ?? [],
            command: config?.cmd ?? [],
            environment: config?.env ?? [],
            workingDirectory: config?.workingDir,
            user: config?.user
        )
    }
}

private struct OCIImageConfig: Decodable {
    let entrypoint: [String]?
    let cmd: [String]?
    let env: [String]?
    let workingDir: String?
    let user: String?

    enum CodingKeys: String, CodingKey {
        case entrypoint = "Entrypoint"
        case cmd = "Cmd"
        case env = "Env"
        case workingDir = "WorkingDir"
        case user = "User"
    }
}

/// Minimal, traversal-safe POSIX tar reader for OCI and Docker save archives.
/// PAX metadata is supported because common Docker archive writers use the
/// restricted PAX format even when all paths fit in a ustar header.
private enum TarArchive {
    struct Header {
        let path: String
        let size: Int
        let type: UInt8
    }

    static func read(_ archive: URL) throws -> [String: Data] {
        let data = try Data(contentsOf: archive, options: [.mappedIfSafe])
        var offset = 0
        var entries: [String: Data] = [:]
        var paxPath: String?
        while offset + 512 <= data.count {
            // Materialize a fresh `Data` value so field offsets below are
            // relative to zero. A `Data.SubSequence` retains the archive's
            // original indices and would trap on the second header.
            let block = Data(data[offset..<(offset + 512)])
            offset += 512
            if block.allSatisfy({ $0 == 0 }) { break }
            let header = try parseHeader(block)
            guard offset + header.size <= data.count else {
                throw EngineImageStoreError.archiveMalformed("tar member exceeds archive")
            }
            let member = Data(data[offset..<(offset + header.size)])
            offset += ((header.size + 511) / 512) * 512

            switch header.type {
            case 0, 48: // regular file
                let path = normalizedRegularPath(paxPath ?? header.path, size: member.count)
                paxPath = nil
                try validatePath(path)
                entries[path] = member
            case 53: // directory ('5' in the tar wire format)
                paxPath = nil
            case 120: // PAX extended attributes
                paxPath = parsePAXPath(member)
            case 103: // global PAX attributes
                // BuildKit's Docker exporter emits a global PAX metadata
                // member. This reader does not honor global path overrides,
                // so it cannot redirect a later archive member; safely skip
                // the metadata and retain the pending per-file PAX state.
                continue
            case 50, 49, 51, 52, 55, 76: // links, GNU long name
                let path = paxPath ?? header.path
                paxPath = nil
                throw EngineImageStoreError.archiveContainsRejectedPaths([
                    path + " (tar type " + String(header.type) + ")",
                ])
            default:
                paxPath = nil
                throw EngineImageStoreError.archiveMalformed("unsupported tar member type")
            }
        }
        return entries
    }

    private static func parseHeader(_ block: Data.SubSequence) throws -> Header {
        let name = string(block[0..<100])
        let prefix = string(block[345..<500])
        let path = prefix.isEmpty ? name : prefix + "/" + name
        guard let size = Int(string(block[124..<136]).trimmingCharacters(in: .whitespacesAndNewlines), radix: 8) else {
            throw EngineImageStoreError.archiveMalformed("invalid tar member size")
        }
        return Header(path: path, size: size, type: block[156])
    }

    private static func string(_ bytes: Data.SubSequence) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func parsePAXPath(_ data: Data) -> String? {
        var cursor = 0
        while cursor < data.count {
            guard let end = data[cursor...].firstIndex(of: 0x0a) else { break }
            let line = String(decoding: data[cursor..<end], as: UTF8.self)
            cursor = end + 1
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals]
            if key == "path" {
                return String(line[line.index(after: equals)...])
            }
        }
        return nil
    }

    private static func validatePath(_ path: String) throws {
        guard !path.isEmpty, !path.contains("\0"), !path.hasPrefix("/"),
              path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ $0 != "." && $0 != ".." && !$0.isEmpty }) else {
            throw EngineImageStoreError.archiveContainsRejectedPaths([path])
        }
    }

    /// Some tar writers encode zero-byte directory markers as regular members
    /// whose names end in `/`. They carry no image bytes; normalize only that
    /// exact representation before applying the normal traversal checks. A
    /// non-empty member keeps its original path and is rejected rather than
    /// being reinterpreted as a directory.
    private static func normalizedRegularPath(_ path: String, size: Int) -> String {
        guard size == 0 else { return path }
        var normalized = path
        while normalized.last == "/" {
            normalized.removeLast()
        }
        return normalized
    }
}
