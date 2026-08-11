import Foundation

public enum EngineEventAction: String, Codable, Sendable {
    case create
    case start
    case die
    case stop
    case destroy
    case update
}

public struct EngineEvent: Encodable, Equatable, Sendable {
    public let action: EngineEventAction
    public let containerID: ContainerID?
    public let attributes: [String: String]
    public let timestamp: Date

    public init(
        action: EngineEventAction,
        containerID: ContainerID? = nil,
        attributes: [String: String] = [:],
        timestamp: Date = Date()
    ) {
        self.action = action
        self.containerID = containerID
        self.attributes = attributes
        self.timestamp = timestamp
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(action.rawValue, forKey: .status)
        try values.encodeIfPresent(containerID?.rawValue, forKey: .id)
        try values.encode("container", forKey: .type)
        try values.encode(action.rawValue, forKey: .action)
        if let containerID {
            try values.encode(
                DockerEventActor(id: containerID.rawValue, attributes: attributes),
                forKey: .actor
            )
        }
        let seconds = Int64(timestamp.timeIntervalSince1970)
        try values.encode(seconds, forKey: .time)
        try values.encode(Int64(timestamp.timeIntervalSince1970 * 1_000_000_000), forKey: .timeNano)
    }

    private enum CodingKeys: String, CodingKey {
        case status
        case id
        case type
        case action
        case actor = "Actor"
        case time
        case timeNano
    }
}

private struct DockerEventActor: Encodable, Sendable {
    let id: String
    let attributes: [String: String]

    enum CodingKeys: String, CodingKey {
        case id = "ID"
        case attributes = "Attributes"
    }
}
