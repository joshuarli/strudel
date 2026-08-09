import EngineModel

public struct RegistryClient: Sendable {
    public init() {}

    public func resolve(_ reference: ImageReference) async throws -> ImageRecord {
        throw RegistryError.notImplemented(reference)
    }
}

public enum RegistryError: Error, Equatable, Sendable {
    case notImplemented(ImageReference)
}
