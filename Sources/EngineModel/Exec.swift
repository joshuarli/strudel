import Foundation

public struct ExecID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

public struct ExecRecord: Codable, Equatable, Sendable {
    public let id: ExecID
    public let containerID: ContainerID
    public let command: [String]
    public var running: Bool

    public init(id: ExecID, containerID: ContainerID, command: [String], running: Bool = false) {
        self.id = id
        self.containerID = containerID
        self.command = command
        self.running = running
    }
}
