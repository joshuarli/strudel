import Foundation

/// A normalized absolute host filesystem path. Keeping this separate from
/// `URL` prevents a non-file URL or a relative path from crossing the native
/// filesystem-sharing boundary.
public struct HostPath: Hashable, Codable, Sendable, CustomStringConvertible {
    public let url: URL

    public init(_ url: URL) throws {
        guard url.isFileURL else {
            throw HostPathError.notAFileURL
        }
        guard !url.path.isEmpty, url.path.hasPrefix("/") else {
            throw HostPathError.notAbsolute
        }
        guard !url.path.contains("\0") else {
            throw HostPathError.containsNUL
        }
        self.url = url.standardizedFileURL
    }

    public init(path: String) throws {
        guard !path.isEmpty, path.hasPrefix("/") else {
            throw HostPathError.notAbsolute
        }
        try self.init(URL(fileURLWithPath: path))
    }

    public var path: String { url.path }
    public var description: String { path }

    public func isDescendant(of ancestor: HostPath) -> Bool {
        let ancestorComponents = ancestor.url.standardizedFileURL.pathComponents
        let candidateComponents = url.standardizedFileURL.pathComponents
        guard candidateComponents.count > ancestorComponents.count else {
            return false
        }
        return candidateComponents.prefix(ancestorComponents.count).elementsEqual(ancestorComponents)
    }

    public func exists(using fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: path)
    }

    public func isSymbolicLink(using fileManager: FileManager = .default) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: path) else {
            return false
        }
        return (attributes[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    public init(from decoder: any Decoder) throws {
        try self.init(path: decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(path)
    }
}

public enum HostPathError: Error, Equatable, Sendable {
    case notAFileURL
    case notAbsolute
    case containsNUL
}

/// A canonical absolute Linux guest path. Dot segments are resolved without
/// touching the host filesystem; an attempt to walk above `/` is rejected.
public struct ContainerPath: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw ContainerPathError.empty
        }
        guard !rawValue.contains("\0") else {
            throw ContainerPathError.containsNUL
        }
        guard rawValue.hasPrefix("/") else {
            throw ContainerPathError.notAbsolute
        }

        var components: [Substring] = []
        for component in rawValue.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".":
                continue
            case "..":
                guard !components.isEmpty else {
                    throw ContainerPathError.escapesRoot
                }
                components.removeLast()
            default:
                components.append(component)
            }
        }
        self.rawValue = components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum ContainerPathError: Error, Equatable, Sendable {
    case empty
    case notAbsolute
    case containsNUL
    case escapesRoot
}

/// A bind mount request ready for translation to the runtime's filesystem-sharing
/// primitive. Construction validates representation; `validateSource()` is an
/// explicit existence check used immediately before a container is prepared.
public struct BindMount: Codable, Sendable, Equatable {
    public let source: HostPath
    public let destination: ContainerPath
    public let readOnly: Bool

    public init(source: HostPath, destination: ContainerPath, readOnly: Bool = false) {
        self.source = source
        self.destination = destination
        self.readOnly = readOnly
    }

    public init(source: URL, destination: String, readOnly: Bool = false) throws {
        self.init(
            source: try HostPath(source),
            destination: try ContainerPath(destination),
            readOnly: readOnly
        )
    }

    public func validateSource(using fileManager: FileManager = .default) throws {
        guard source.exists(using: fileManager) else {
            throw BindMountError.sourceNotFound(source)
        }
    }
}

public enum BindMountError: Error, Equatable, Sendable {
    case sourceNotFound(HostPath)
}

/// The resolved named-volume mount passed to a runtime preparation boundary.
/// It carries both the stable Engine identity and the durable host path so a
/// runtime never has to reconstruct a path from an unvalidated string.
public struct NamedVolumeMount: Codable, Sendable, Equatable {
    public let volume: LocalVolumeName
    public let source: HostPath
    public let destination: ContainerPath
    public let readOnly: Bool

    public init(
        volume: LocalVolumeName,
        source: HostPath,
        destination: ContainerPath,
        readOnly: Bool = false
    ) {
        self.volume = volume
        self.source = source
        self.destination = destination
        self.readOnly = readOnly
    }
}
