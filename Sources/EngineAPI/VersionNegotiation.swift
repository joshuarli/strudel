import Foundation

public struct DockerAPIVersion: Comparable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int

    public init(_ value: String) throws {
        let components = value.split(separator: ".", omittingEmptySubsequences: true)
        guard components.count == 2,
              let major = Int(components[0]),
              let minor = Int(components[1]),
              major >= 0,
              minor >= 0 else {
            throw DockerVersionError.invalid(value)
        }
        self.major = major
        self.minor = minor
    }

    public var description: String { "\(major).\(minor)" }

    public static func < (lhs: DockerAPIVersion, rhs: DockerAPIVersion) -> Bool {
        lhs.major == rhs.major ? lhs.minor < rhs.minor : lhs.major < rhs.major
    }

    /// Docker 29.4 (the currently supported upstream CLI at M1) negotiates
    /// Engine API 1.54. Keep this range explicit so unsupported clients receive
    /// a Docker error instead of being routed with subtly different semantics.
    public static let minimum = try! DockerAPIVersion("1.40")
    public static let current = try! DockerAPIVersion("1.54")
}

public enum DockerVersionError: Error, Equatable, Sendable {
    case invalid(String)
    case unsupported(DockerAPIVersion)

    var message: String {
        switch self {
        case .invalid(let value):
            "invalid Docker API version \(value)"
        case .unsupported(let version) where version < .minimum:
            "client API version \(version) is too old. Minimum supported API version is \(DockerAPIVersion.minimum)"
        case .unsupported(let version):
            "client API version \(version) is too new. Maximum supported API version is \(DockerAPIVersion.current)"
        }
    }
}

public enum VersionNegotiation {
    public static func routePath(for path: String) throws -> String {
        guard path.hasPrefix("/v1.") else {
            return path
        }

        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard let versionComponent = components.first else {
            return "/"
        }
        let versionText = versionComponent.dropFirst(1)
        let version = try DockerAPIVersion(String(versionText))
        guard version >= .minimum, version <= .current else {
            throw DockerVersionError.unsupported(version)
        }

        let route = components.dropFirst().joined(separator: "/")
        return route.isEmpty ? "/" : "/" + route
    }
}
