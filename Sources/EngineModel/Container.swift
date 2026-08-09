import Foundation

public struct ContainerID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

public enum ContainerLifecycleState: String, Codable, Sendable {
    case created
    case running
    case paused
    case exited
    case dead
}

public struct ContainerRecord: Codable, Equatable, Sendable {
    public let id: ContainerID
    public var name: String
    public let image: ImageReference
    public var command: [String]
    public var state: ContainerLifecycleState
    public let createdAt: Date

    public init(
        id: ContainerID,
        name: String,
        image: ImageReference,
        command: [String],
        state: ContainerLifecycleState = .created,
        createdAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.image = image
        self.command = command
        self.state = state
        self.createdAt = createdAt
    }
}
