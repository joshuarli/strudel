import Containerization
import ContainerizationArchive
import ContainerizationError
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
}

public enum EngineImageStoreError: Error, Equatable, Sendable {
    case invalidArchiveURL
    case archiveContainsRejectedPaths([String])
    case archiveContainsNoImage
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
