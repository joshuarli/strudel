import Foundation

public struct PublishedPort: Codable, Equatable, Hashable, Sendable {
    public let hostPort: UInt16
    public let containerPort: UInt16
    public let protocolName: String

    public init(hostPort: UInt16, containerPort: UInt16, protocolName: String = "tcp") {
        self.hostPort = hostPort
        self.containerPort = containerPort
        self.protocolName = protocolName
    }
}
