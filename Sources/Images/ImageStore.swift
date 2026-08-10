import Containerization
import ContainerizationError
import EngineModel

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
}
