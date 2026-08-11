import EngineModel
import Foundation

/// A Docker named-volume name validated at the Volumes boundary.
///
/// `EngineModel.VolumeName` predates M5 and is intentionally a lossless string
/// wrapper. Volume operations must not use that wrapper as a filesystem path
/// until the local-driver rules have been applied, so this type is the only
/// name accepted by the new volume APIs.
public struct LocalVolumeName: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw LocalVolumeNameError.empty
        }
        guard rawValue.utf8.count <= 255 else {
            throw LocalVolumeNameError.tooLong
        }
        guard rawValue.unicodeScalars.allSatisfy(Self.isPermitted),
              let first = rawValue.unicodeScalars.first,
              Self.isAlphaNumeric(first) else {
            throw LocalVolumeNameError.invalid
        }
        self.rawValue = rawValue
    }

    public init(_ name: VolumeName) throws {
        try self.init(name.rawValue)
    }

    public var engineName: VolumeName { VolumeName(rawValue) }
    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    private static func isPermitted(_ scalar: Unicode.Scalar) -> Bool {
        isAlphaNumeric(scalar) || scalar == "_" || scalar == "." || scalar == "-"
    }

    private static func isAlphaNumeric(_ scalar: Unicode.Scalar) -> Bool {
        ("A"..."Z").contains(Character(scalar)) ||
            ("a"..."z").contains(Character(scalar)) ||
            ("0"..."9").contains(Character(scalar))
    }
}

public enum LocalVolumeNameError: Error, Equatable, Sendable {
    case empty
    case invalid
    case tooLong
}

/// M5 deliberately implements only Docker's local volume driver. The enum
/// keeps unsupported drivers out of the native storage boundary instead of
/// carrying an arbitrary driver string through the runtime.
public enum VolumeDriver: String, Codable, Equatable, Hashable, Sendable {
    case local

    public init(_ rawValue: String) throws {
        guard let driver = Self(rawValue: rawValue) else {
            throw VolumeDriverError.unsupported(rawValue)
        }
        self = driver
    }
}

public enum VolumeDriverError: Error, Equatable, Sendable {
    case unsupported(String)
}

/// Client-defined labels remain a map at the API edge, but are contained in a
/// named value so volume records do not expose an untyped metadata dictionary.
public struct VolumeLabels: Codable, Equatable, Sendable {
    public let values: [String: String]

    public init() {
        self.values = [:]
    }

    public init(validating values: [String: String]) throws {
        guard values.keys.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }),
              values.values.allSatisfy({ !$0.contains("\0") }) else {
            throw VolumeLabelsError.invalid
        }
        self.values = values
    }

    public init(from decoder: any Decoder) throws {
        try self.init(validating: decoder.singleValueContainer().decode([String: String].self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(values)
    }
}

public enum VolumeLabelsError: Error, Equatable, Sendable {
    case invalid
}

/// The durable local-driver record. The mount path is a validated host path,
/// not a persisted string that a caller may reinterpret differently later.
public struct LocalVolumeRecord: Codable, Equatable, Sendable {
    public let name: LocalVolumeName
    public let driver: VolumeDriver
    public let mountPath: HostPath
    public let labels: VolumeLabels
    public let createdAt: Date

    public init(
        name: LocalVolumeName,
        driver: VolumeDriver = .local,
        mountPath: HostPath,
        labels: VolumeLabels = VolumeLabels(),
        createdAt: Date = Date()
    ) {
        self.name = name
        self.driver = driver
        self.mountPath = mountPath
        self.labels = labels
        self.createdAt = createdAt
    }
}

/// The complete persisted volume catalog. Replacing this value is the atomic
/// persistence hook used by `VolumeManager`; adapters can map it to the
/// repository's existing state service without exposing file-layout details.
public struct VolumeCatalog: Codable, Equatable, Sendable {
    public let volumes: [LocalVolumeRecord]

    public init(volumes: [LocalVolumeRecord] = []) throws {
        var names = Set<LocalVolumeName>()
        for volume in volumes where !names.insert(volume.name).inserted {
            throw VolumeCatalogError.duplicateName(volume.name)
        }
        self.volumes = volumes.sorted { $0.name.rawValue < $1.name.rawValue }
    }

    public func volume(named name: LocalVolumeName) -> LocalVolumeRecord? {
        volumes.first { $0.name == name }
    }

    public func adding(_ volume: LocalVolumeRecord) throws -> VolumeCatalog {
        guard self.volume(named: volume.name) == nil else {
            throw VolumeCatalogError.duplicateName(volume.name)
        }
        return try VolumeCatalog(volumes: volumes + [volume])
    }

    public func removing(_ name: LocalVolumeName) throws -> VolumeCatalog {
        guard self.volume(named: name) != nil else {
            throw VolumeCatalogError.notFound(name)
        }
        return try VolumeCatalog(volumes: volumes.filter { $0.name != name })
    }

    public init(from decoder: any Decoder) throws {
        try self.init(volumes: decoder.singleValueContainer().decode([LocalVolumeRecord].self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(volumes)
    }
}

public enum VolumeCatalogError: Error, Equatable, Sendable {
    case duplicateName(LocalVolumeName)
    case notFound(LocalVolumeName)
}
