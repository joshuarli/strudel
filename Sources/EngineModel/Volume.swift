import Foundation

public struct VolumeName: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

public struct VolumeRecord: Codable, Equatable, Sendable {
    public let name: VolumeName
    public let mountPath: String
    public let createdAt: Date

    public init(name: VolumeName, mountPath: String, createdAt: Date = Date()) {
        self.name = name
        self.mountPath = mountPath
        self.createdAt = createdAt
    }
}
