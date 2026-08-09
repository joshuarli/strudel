import Foundation

public struct BindMount: Sendable, Equatable {
    public let source: URL
    public let destination: String
    public let readOnly: Bool

    public init(source: URL, destination: String, readOnly: Bool = false) {
        self.source = source
        self.destination = destination
        self.readOnly = readOnly
    }
}
