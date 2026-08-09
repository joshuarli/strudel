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

    public static let minimum = try! DockerAPIVersion("1.41")
    public static let current = try! DockerAPIVersion("1.52")
}

public enum DockerVersionError: Error, Equatable, Sendable {
    case invalid(String)
    case unsupported(DockerAPIVersion)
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
