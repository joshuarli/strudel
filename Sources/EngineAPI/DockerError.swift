import Foundation

public struct DockerError: Error, Codable, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var response: HTTPResponse {
        .json(status: 500, value: self)
    }
}
