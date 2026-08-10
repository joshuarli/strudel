import EngineModel

public struct RuntimeSpecification: Sendable, Equatable {
    public let containerID: ContainerID
    public let image: ImageReference
    public let command: [String]

    public init(containerID: ContainerID, image: ImageReference, command: [String]) {
        self.containerID = containerID
        self.image = image
        self.command = command
    }
}

public protocol Runtime: Sendable {
    func prepare(_ specification: RuntimeSpecification) async throws
    func start(_ containerID: ContainerID) async throws
    func wait(_ containerID: ContainerID) async throws -> ProcessOutput
    func stop(_ containerID: ContainerID) async throws
    func destroy(_ containerID: ContainerID) async throws
}

public enum RuntimeError: Error, Equatable, Sendable {
    case unavailable
    case notImplemented
    case containerNotFound(ContainerID)
    case duplicateContainer(ContainerID)
}
