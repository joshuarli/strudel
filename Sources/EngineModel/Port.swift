import Foundation

/// M4 deliberately supports only TCP publication. UDP is represented so the
/// Engine can reject it explicitly instead of accepting a request it cannot
/// forward correctly.
public enum TransportProtocol: String, Codable, Equatable, Hashable, Sendable {
    case tcp
    case udp
}

public struct PublishedPort: Codable, Equatable, Hashable, Sendable {
    public let hostPort: UInt16
    public let containerPort: UInt16
    public let transport: TransportProtocol

    public init(hostPort: UInt16, containerPort: UInt16, transport: TransportProtocol = .tcp) {
        self.hostPort = hostPort
        self.containerPort = containerPort
        self.transport = transport
    }
}
