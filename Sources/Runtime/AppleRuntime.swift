import Containerization
import EngineModel

public actor AppleRuntime: Runtime {
    public typealias NativeContainer = any Container

    public init() {}

    public func prepare(_ specification: RuntimeSpecification) async throws {
        _ = specification
        throw RuntimeError.notImplemented
    }

    public func start(_ containerID: ContainerID) async throws {
        _ = containerID
        throw RuntimeError.notImplemented
    }

    public func stop(_ containerID: ContainerID) async throws {
        _ = containerID
        throw RuntimeError.notImplemented
    }

    public func destroy(_ containerID: ContainerID) async throws {
        _ = containerID
        throw RuntimeError.notImplemented
    }
}
