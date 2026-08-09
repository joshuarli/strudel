import Foundation

public struct ImageReference: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

public struct ImageRecord: Codable, Equatable, Sendable {
    public let reference: ImageReference
    public let digest: String?
    public let architecture: String
    public let createdAt: Date

    public init(
        reference: ImageReference,
        digest: String? = nil,
        architecture: String = "arm64",
        createdAt: Date = .now
    ) {
        self.reference = reference
        self.digest = digest
        self.architecture = architecture
        self.createdAt = createdAt
    }
}
