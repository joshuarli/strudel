import Foundation

public struct DockerAPIVersion: Comparable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int

    public init(_ value: String) throws {
        guard let separator = value.firstIndex(of: "."),
              separator != value.startIndex,
              separator < value.index(before: value.endIndex) else {
            throw DockerVersionError.invalid(value)
        }
        let minorStart = value.index(after: separator)
        var cursor = minorStart
        while cursor < value.endIndex {
            if value[cursor] == "." {
                throw DockerVersionError.invalid(value)
            }
            cursor = value.index(after: cursor)
        }
        guard let major = Int(value[..<separator]),
              let minor = Int(value[minorStart...]),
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

        let versionStart = path.index(path.startIndex, offsetBy: 2)
        guard let versionEnd = path[versionStart...].firstIndex(of: "/") else {
            return "/"
        }
        let versionText = path[versionStart..<versionEnd]
        let version = try DockerAPIVersion(String(versionText))
        guard version >= .minimum, version <= .current else {
            throw DockerVersionError.unsupported(version)
        }

        return String(path[versionEnd...])
    }
}
