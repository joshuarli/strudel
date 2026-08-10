import Foundation
import Volumes

public enum DockerVolumeAPIError: Error, Equatable, Sendable {
    case unsupportedDriver(String)
}

public struct DockerVolumeCreateRequest: Decodable, Sendable {
    public let name: LocalVolumeName?
    public let driver: VolumeDriver
    public let labels: VolumeLabels

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case driver = "Driver"
        case labels = "Labels"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let rawName = try values.decodeIfPresent(String.self, forKey: .name), !rawName.isEmpty {
            name = try LocalVolumeName(rawName)
        } else {
            name = nil
        }
        let rawDriver = try values.decodeIfPresent(String.self, forKey: .driver) ?? "local"
        do {
            driver = try VolumeDriver(rawDriver)
        } catch {
            throw DockerVolumeAPIError.unsupportedDriver(rawDriver)
        }
        if let labels = try values.decodeIfPresent([String: String].self, forKey: .labels) {
            self.labels = try VolumeLabels(validating: labels)
        } else {
            labels = VolumeLabels()
        }
    }
}

public struct DockerVolumeResource: Encodable, Sendable {
    public let name: LocalVolumeName
    public let driver: VolumeDriver
    public let mountpoint: HostPath
    public let createdAt: Date
    public let labels: VolumeLabels

    public init(record: LocalVolumeRecord) {
        name = record.name
        driver = record.driver
        mountpoint = record.mountPath
        createdAt = record.createdAt
        labels = record.labels
    }

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case driver = "Driver"
        case mountpoint = "Mountpoint"
        case createdAt = "CreatedAt"
        case labels = "Labels"
        case scope = "Scope"
        case options = "Options"
        case status = "Status"
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(name.rawValue, forKey: .name)
        try values.encode(driver.rawValue, forKey: .driver)
        try values.encode(mountpoint.path, forKey: .mountpoint)
        try values.encode(createdAt.ISO8601Format(), forKey: .createdAt)
        try values.encode(labels.values, forKey: .labels)
        try values.encode("local", forKey: .scope)
        try values.encode([String: String](), forKey: .options)
        try values.encode([String: String](), forKey: .status)
    }
}

public struct DockerVolumeListResponse: Encodable, Sendable {
    public let volumes: [DockerVolumeResource]
    public let warnings: [String]

    public init(volumes: [DockerVolumeResource], warnings: [String] = []) {
        self.volumes = volumes
        self.warnings = warnings
    }

    enum CodingKeys: String, CodingKey {
        case volumes = "Volumes"
        case warnings = "Warnings"
    }
}
