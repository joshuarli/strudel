import EngineModel

public struct PortForwarder: Sendable {
    public init() {}

    public func publish(_ port: PublishedPort) async throws {
        _ = port
    }
}
