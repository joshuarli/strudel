import Foundation

public enum EngineEventAction: String, Codable, Sendable {
    case create
    case start
    case stop
    case destroy
}

public struct EngineEvent: Codable, Equatable, Sendable {
    public let action: EngineEventAction
    public let containerID: ContainerID?
    public let timestamp: Date

    public init(action: EngineEventAction, containerID: ContainerID? = nil, timestamp: Date = .now) {
        self.action = action
        self.containerID = containerID
        self.timestamp = timestamp
    }
}
