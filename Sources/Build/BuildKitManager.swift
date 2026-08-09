import EngineModel
import Foundation

public actor BuildKitManager {
    public init() {}

    public func build(context: URL, tag: ImageReference) async throws {
        _ = context
        _ = tag
        throw BuildError.notImplemented
    }
}

public enum BuildError: Error, Equatable, Sendable {
    case notImplemented
}
