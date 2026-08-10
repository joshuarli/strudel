import Containerization
import ContainerizationArchive
import ContainerizationError
import ContainerizationOCI
import EngineModel
import Foundation

/// Docker-facing image operations backed by Containerization's durable OCI
/// content store. This is intentionally a thin translation, not a second image
/// store: runtime and Engine API share exactly the same image descriptors.
public actor EngineImageStore {
    private let nativeStore: Containerization.ImageStore

    public init(nativeStore: Containerization.ImageStore) {
        self.nativeStore = nativeStore
    }

    public func pull(_ reference: ImageReference) async throws -> ImageRecord {
        let reference = reference.canonicalDockerReference()
        let image = try await nativeStore.pull(reference: reference.rawValue, platform: .current)
        return ImageRecord(
            reference: ImageReference(image.reference),
            digest: image.digest,
            architecture: .arm64
        )
    }

    public func image(for reference: ImageReference) async throws -> ImageRecord? {
        let reference = reference.canonicalDockerReference()
        do {
            let image = try await nativeStore.get(reference: reference.rawValue)
            return ImageRecord(
                reference: ImageReference(image.reference),
                digest: image.digest,
                architecture: .arm64
            )
        } catch let error as ContainerizationError where error.code == .notFound {
            // The native store's typed not-found error is deliberately hidden
            // here; higher layers map an absent local image to Docker's 404.
            return nil
        }
    }

    public func list() async throws -> [ImageRecord] {
        try await nativeStore.list().map {
            ImageRecord(reference: ImageReference($0.reference), digest: $0.digest, architecture: .arm64)
        }
    }

    public func delete(_ reference: ImageReference) async throws {
        try await nativeStore.delete(reference: reference.canonicalDockerReference().rawValue, performCleanup: true)
    }

    public func tag(existing: ImageReference, as newReference: ImageReference) async throws -> ImageRecord {
        let image = try await nativeStore.tag(
            existing: existing.canonicalDockerReference().rawValue,
            new: newReference.canonicalDockerReference().rawValue
        )
        return ImageRecord(reference: ImageReference(image.reference), digest: image.digest, architecture: .arm64)
    }

    public func metadata(for reference: ImageReference) async throws -> EngineImageMetadata {
        let image = try await nativeStore.get(reference: reference.canonicalDockerReference().rawValue)
        let manifest = try? await image.manifest(for: .current)
        return EngineImageMetadata(
            record: ImageRecord(reference: ImageReference(image.reference), digest: image.digest, architecture: .arm64),
            mediaType: image.mediaType,
            descriptorSize: image.descriptor.size,
            layerDigests: manifest?.layers.map(\.digest) ?? []
        )
    }

    public func metadataList() async throws -> [EngineImageMetadata] {
        try await nativeStore.list().map { image in
            EngineImageMetadata(
                record: ImageRecord(reference: ImageReference(image.reference), digest: image.digest, architecture: .arm64),
                mediaType: image.mediaType,
                descriptorSize: image.descriptor.size,
                layerDigests: []
            )
        }
    }

    public func configuration(for reference: ImageReference) async throws -> EngineImageConfiguration {
        let image = try await nativeStore.get(reference: reference.canonicalDockerReference().rawValue)
        let config = try await image.config(for: .current).config
        return EngineImageConfiguration(
            entrypoint: config?.entrypoint ?? [],
            command: config?.cmd ?? [],
            environment: config?.env ?? [],
            workingDirectory: config?.workingDir,
            user: config?.user
        )
    }

    /// Imports BuildKit's file-backed OCI tar output into the same native
    /// content store used by pulls and runtime preparation. Extraction is
    /// delegated to ContainerizationArchive, which rejects traversal and
    /// symlink escapes before ImageStore sees the OCI layout.
    public func importOCIArchive(
        at archive: URL,
        as reference: ImageReference
    ) async throws -> ImageRecord {
        guard archive.isFileURL, archive.host == nil, archive.path.hasPrefix("/") else {
            throw EngineImageStoreError.invalidArchiveURL
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("strudel-oci-import-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let reader = try ArchiveReader(file: archive)
        let rejected = try reader.extractContents(to: root)
        guard rejected.isEmpty else {
            throw EngineImageStoreError.archiveContainsRejectedPaths(rejected)
        }
        let loaded = try await nativeStore.load(from: root)
        guard let first = loaded.first else {
            throw EngineImageStoreError.archiveContainsNoImage
        }

        let target = reference.canonicalDockerReference()
        if first.reference != target.rawValue {
            _ = try await nativeStore.tag(existing: first.reference, new: target.rawValue)
        }
        let image = try await nativeStore.get(reference: target.rawValue)
        return ImageRecord(
            reference: ImageReference(image.reference),
            digest: image.digest,
            architecture: .arm64
        )
    }

    /// Converts Docker's `manifest.json` save format into an OCI Image Layout
    /// before handing it to Containerization's transactional loader. The
    /// conversion copies blobs through `ContentWriter`, so layer/config
    /// digests are calculated from the exact archive bytes and large layers
    /// never become a Swift `Data` value.
    public func importDockerArchive(at archive: URL) async throws -> [ImageRecord] {
        guard archive.isFileURL, archive.host == nil, archive.path.hasPrefix("/") else {
            throw EngineImageStoreError.invalidArchiveURL
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("strudel-docker-import-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let reader = try ArchiveReader(file: archive)
        let rejected = try reader.extractContents(to: root)
        guard rejected.isEmpty else {
            throw EngineImageStoreError.archiveContainsRejectedPaths(rejected)
        }

        let manifestURL = try archiveMember("manifest.json", in: root)
        let manifests = try JSONDecoder().decode([DockerSaveManifest].self, from: Data(contentsOf: manifestURL))
        guard !manifests.isEmpty else {
            throw EngineImageStoreError.archiveContainsNoImage
        }

        let layout = root.appendingPathComponent("oci", isDirectory: true)
        let blobs = layout.appendingPathComponent("blobs/sha256", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let writer = try ContentWriter(for: blobs)
        var imageDescriptors: [Descriptor] = []

        for saved in manifests {
            let configURL = try archiveMember(saved.config, in: root)
            let configData = try Data(contentsOf: configURL)
            let imageConfig = try JSONDecoder().decode(ContainerizationOCI.Image.self, from: configData)
            guard imageConfig.os == "linux", imageConfig.architecture == "arm64" else {
                throw EngineImageStoreError.archiveUnsupportedPlatform(
                    os: imageConfig.os,
                    architecture: imageConfig.architecture
                )
            }

            let configBlob = try writer.create(from: configURL)
            let configDescriptor = ContainerizationOCI.Descriptor(
                mediaType: MediaTypes.dockerImageConfig,
                digest: configBlob.digest.digestString,
                size: configBlob.size
            )
            var layerDescriptors: [ContainerizationOCI.Descriptor] = []
            for layer in saved.layers {
                let layerURL = try archiveMember(layer, in: root)
                let blob = try writer.create(from: layerURL)
                layerDescriptors.append(ContainerizationOCI.Descriptor(
                    mediaType: try Self.dockerLayerMediaType(at: layerURL),
                    digest: blob.digest.digestString,
                    size: blob.size
                ))
            }

            let manifest = ContainerizationOCI.Manifest(config: configDescriptor, layers: layerDescriptors)
            let manifestBlob = try writer.create(from: manifest)
            let platform = ContainerizationOCI.Platform(
                arch: imageConfig.architecture,
                os: imageConfig.os,
                osFeatures: imageConfig.osFeatures,
                variant: imageConfig.variant
            )
            let references = saved.repoTags.isEmpty
                ? ["untagged@" + manifestBlob.digest.digestString]
                : saved.repoTags.map { ImageReference($0).canonicalDockerReference().rawValue }
            for reference in references {
                imageDescriptors.append(
                    ContainerizationOCI.Descriptor(
                        mediaType: MediaTypes.imageManifest,
                        digest: manifestBlob.digest.digestString,
                        size: manifestBlob.size,
                        annotations: [AnnotationKeys.containerizationImageName: reference],
                        platform: platform
                    )
                )
            }
        }

        let index = ContainerizationOCI.Index(manifests: imageDescriptors)
        try JSONEncoder().encode(["imageLayoutVersion": "1.0.0"])
            .write(to: layout.appendingPathComponent("oci-layout"), options: .atomic)
        try JSONEncoder().encode(index)
            .write(to: layout.appendingPathComponent("index.json"), options: .atomic)

        let loaded = try await nativeStore.load(from: layout)
        return loaded.map {
            ImageRecord(
                reference: ImageReference($0.reference),
                digest: $0.digest,
                architecture: .arm64
            )
        }
    }

    private static func dockerLayerMediaType(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let signature = try handle.read(upToCount: 2) ?? Data()
        // Docker's save format does not record compression in manifest.json.
        // BuildKit emits gzip-compressed layer.tar members, while older
        // producers may emit an uncompressed tar, so recover the OCI media
        // type from the file signature before runtime unpacking.
        if signature == Data([0x1f, 0x8b]) {
            return MediaTypes.dockerImageLayerGzip
        }
        return MediaTypes.dockerImageLayer
    }

    private func archiveMember(_ name: String, in root: URL) throws -> URL {
        guard !name.isEmpty,
              !name.contains("\0"),
              !name.hasPrefix("/"),
              name.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ $0 != "." && $0 != ".." && !$0.isEmpty }) else {
            throw EngineImageStoreError.archiveContainsRejectedPaths([name])
        }
        let member = root.appendingPathComponent(name)
        guard member.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/") else {
            throw EngineImageStoreError.archiveContainsRejectedPaths([name])
        }
        let values = try member.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw EngineImageStoreError.archiveContainsRejectedPaths([name])
        }
        return member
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
}

public enum EngineImageStoreError: Error, Equatable, Sendable {
    case invalidArchiveURL
    case archiveContainsRejectedPaths([String])
    case archiveContainsNoImage
    case archiveUnsupportedPlatform(os: String, architecture: String)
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

public struct EngineImageConfiguration: Sendable, Equatable {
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
