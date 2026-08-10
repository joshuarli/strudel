import Foundation

public struct ImageReference: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    /// Converts Docker's familiar shorthand (`alpine`, `redis:7`) to the OCI
    /// reference Containerization's registry client consumes. References with
    /// an explicit registry are preserved; a missing tag means `latest`.
    public func canonicalDockerReference() -> ImageReference {
        let originalComponents = rawValue.split(separator: "/", omittingEmptySubsequences: false)
        let firstOriginalComponent = originalComponents.first.map(String.init) ?? ""
        let firstComponentWithoutTag = firstOriginalComponent.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
        let hasRegistry = firstComponentWithoutTag.contains(".") ||
            (originalComponents.count > 1 && firstOriginalComponent.contains(":")) ||
            firstComponentWithoutTag == "localhost"
        let nameAndTag: String
        if rawValue.contains("@") || rawValue.lastPathComponentContainsTag {
            nameAndTag = rawValue
        } else {
            nameAndTag = "\(rawValue):latest"
        }

        if hasRegistry {
            return ImageReference(nameAndTag)
        }
        if originalComponents.count == 1 {
            return ImageReference("docker.io/library/\(nameAndTag)")
        }
        return ImageReference("docker.io/\(nameAndTag)")
    }
}

private extension String {
    var lastPathComponentContainsTag: Bool {
        let lastComponent = split(separator: "/", omittingEmptySubsequences: false).last ?? ""
        return lastComponent.contains(":")
    }
}

public enum ImageArchitecture: String, Codable, Equatable, Sendable {
    case arm64
}

public struct ImageRecord: Codable, Equatable, Sendable {
    public let reference: ImageReference
    public let digest: String?
    public let architecture: ImageArchitecture
    public let createdAt: Date

    public init(
        reference: ImageReference,
        digest: String? = nil,
        architecture: ImageArchitecture = .arm64,
        createdAt: Date = .now
    ) {
        self.reference = reference
        self.digest = digest
        self.architecture = architecture
        self.createdAt = createdAt
    }
}
