import Foundation

public struct NetworkID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

public struct NetworkRecord: Codable, Equatable, Sendable {
    public let id: NetworkID
    public var name: String
    public var containerIDs: Set<ContainerID>

    public init(id: NetworkID, name: String, containerIDs: Set<ContainerID> = []) {
        self.id = id
        self.name = name
        self.containerIDs = containerIDs
    }
}
