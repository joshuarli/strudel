import EngineModel
import Build
import Foundation

/// The metadata directories owned by the Engine. Content-addressed image data
/// and volume data live outside this store; these directories contain only the
/// small Codable records needed to reconstruct Engine state after a restart.
public enum StateDirectory: String, CaseIterable, Sendable {
    case containers
    case networks
    case volumes
    case execs
    case images
}

/// A typed address for one durable Engine document. The associated model value
/// is also the identity used in the document filename, so a record cannot be
/// loaded through a different namespace by accident.
public enum StateLocation: Hashable, Sendable {
    case container(ContainerID)
    case network(NetworkID)
    case volume(VolumeName)
    case exec(ExecID)
    case image(ImageReference)
    case buildKitConfiguration

    fileprivate var directory: StateDirectory? {
        switch self {
        case .container: .containers
        case .network: .networks
        case .volume: .volumes
        case .exec: .execs
        case .image: .images
        case .buildKitConfiguration: nil
        }
    }

    fileprivate var pathComponent: String {
        switch self {
        case let .container(id): id.rawValue
        case let .network(id): id.rawValue
        case let .volume(name): name.rawValue
        case let .exec(id): id.rawValue
        case let .image(reference): "reference-\(Self.hexEncoded(reference.rawValue))"
        case .buildKitConfiguration: "configuration"
        }
    }

    fileprivate var fileName: String { "\(pathComponent).json" }

    private static func hexEncoded(_ value: String) -> String {
        value.utf8.map { byte in
            let high = String(byte >> 4, radix: 16)
            let low = String(byte & 0x0f, radix: 16)
            return high + low
        }.joined()
    }
}

/// A model record that can be persisted by `StateStore`. The associated key
/// gives the compiler a different load/save contract for each record family;
/// callers never identify records with an unscoped filename string.
public protocol PersistedStateRecord: Codable, Sendable {
    associatedtype Key: Hashable & Sendable

    var stateKey: Key { get }
    static var stateDirectory: StateDirectory { get }
    static func stateLocation(for key: Key) -> StateLocation
}

extension ContainerRecord: PersistedStateRecord {
    public var stateKey: ContainerID { id }
    public static var stateDirectory: StateDirectory { .containers }

    public static func stateLocation(for key: ContainerID) -> StateLocation {
        .container(key)
    }
}

extension NetworkRecord: PersistedStateRecord {
    public var stateKey: NetworkID { id }
    public static var stateDirectory: StateDirectory { .networks }

    public static func stateLocation(for key: NetworkID) -> StateLocation {
        .network(key)
    }
}

extension VolumeRecord: PersistedStateRecord {
    public var stateKey: VolumeName { name }
    public static var stateDirectory: StateDirectory { .volumes }

    public static func stateLocation(for key: VolumeName) -> StateLocation {
        .volume(key)
    }
}

extension ExecRecord: PersistedStateRecord {
    public var stateKey: ExecID { id }
    public static var stateDirectory: StateDirectory { .execs }

    public static func stateLocation(for key: ExecID) -> StateLocation {
        .exec(key)
    }
}

extension ImageRecord: PersistedStateRecord {
    public var stateKey: ImageReference { reference }
    public static var stateDirectory: StateDirectory { .images }

    public static func stateLocation(for key: ImageReference) -> StateLocation {
        .image(key)
    }
}

public enum StateStoreOperation: String, Equatable, Sendable {
    case createDirectory
    case read
    case write
    case replace
    case remove
    case synchronize
}

public enum StateStoreError: Error, Equatable, Sendable {
    case invalidRoot
    case invalidPathComponent
    case missing(StateLocation)
    case corrupt(StateLocation)
    case corruptDirectory(StateDirectory)
    case recordKeyMismatch(StateLocation)
    case recoveryFailed(StateLocation)
    case fileSystem(StateStoreOperation)
}

/// A durable, local metadata store for Engine state.
///
/// Each document is written to a same-directory temporary file, flushed, and
/// atomically replaced into its deterministic destination. A leftover
/// temporary file is treated as an interrupted write: a valid temporary record
/// is promoted when the destination is absent or corrupt, while an invalid
/// temporary record is discarded and never allowed to replace good state.
public actor StateStore {
    public let rootURL: URL

    public var stateURL: URL {
        rootURL.appendingPathComponent("state", isDirectory: true)
    }

    public var buildKitURL: URL {
        rootURL.appendingPathComponent("buildkit", isDirectory: true)
    }

    public init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    /// Returns the deterministic URL for a record or configuration document.
    /// The URL is validated before it is composed, so a model value containing
    /// path traversal can never escape the store's namespace.
    public func url(for location: StateLocation) throws -> URL {
        try documentURL(for: location)
    }

    public func save<Record: PersistedStateRecord>(_ record: Record) throws {
        let location = Record.stateLocation(for: record.stateKey)
        let data = try encode(record)
        try writeAtomically(data, to: try documentURL(for: location), location: location)
    }

    public func load<Record: PersistedStateRecord>(
        _ type: Record.Type,
        for key: Record.Key
    ) throws -> Record {
        let location = Record.stateLocation(for: key)
        let destination = try documentURL(for: location)
        try ensureParentDirectory(for: location)

        return try loadRecord(
            type,
            key: key,
            location: location,
            destination: destination
        )
    }

    public func list<Record: PersistedStateRecord>(_ type: Record.Type) throws -> [Record] {
        try ensureRootDirectory()
        let directory = try recordDirectory(for: Record.self)
        let entries = try contentsOfDirectory(at: directory, operation: .read)
        var records: [(path: String, value: Record)] = []

        let destinations = entries.filter { $0.pathExtension == "json" }
        for destination in destinations {
            let value = try loadRecordFromCandidate(type, destination: destination)
            let location = Record.stateLocation(for: value.stateKey)
            let expectedDestination = try documentURL(for: location)
            guard expectedDestination.standardizedFileURL == destination.standardizedFileURL else {
                throw StateStoreError.recordKeyMismatch(location)
            }
            try removeTemporaryFileIfPresent(for: expectedDestination)
            records.append((destination.path, value))
        }

        let temporaryFiles = entries.filter { $0.pathExtension == "tmp" }
        for temporary in temporaryFiles {
            let destination = temporary.deletingPathExtension()
            switch try itemKind(at: destination) {
            case .regular:
                continue
            case .missing:
                break
            case .symbolicLink, .directory, .other:
                throw StateStoreError.fileSystem(.read)
            }
            guard try itemKind(at: temporary) == .regular else {
                throw StateStoreError.fileSystem(.read)
            }

            let value: Record
            do {
                value = try decode(type, from: temporary, location: nil)
            } catch {
                try removeItem(at: temporary, operation: .remove)
                throw StateStoreError.corruptDirectory(try directoryKind(for: Record.self))
            }

            let location = Record.stateLocation(for: value.stateKey)
            let expectedDestination = try documentURL(for: location)
            let expectedTemporary = temporaryURL(for: expectedDestination)
            guard expectedTemporary.standardizedFileURL == temporary.standardizedFileURL else {
                throw StateStoreError.recordKeyMismatch(location)
            }

            try promoteTemporary(
                temporary,
                to: expectedDestination,
                location: location
            )
            records.append((expectedDestination.path, value))
        }

        return records.sorted { $0.path < $1.path }.map(\.value)
    }

    public func delete<Record: PersistedStateRecord>(
        _ type: Record.Type,
        for key: Record.Key
    ) throws {
        let location = Record.stateLocation(for: key)
        let destination = try documentURL(for: location)
        try ensureParentDirectory(for: location)
        guard try itemKind(at: destination) != .missing else {
            throw StateStoreError.missing(location)
        }
        guard try itemKind(at: destination) == .regular else {
            throw StateStoreError.fileSystem(.remove)
        }
        try removeItem(at: destination, operation: .remove)
        try removeTemporaryFileIfPresent(for: destination)
        try synchronizeDirectory(containing: destination)
    }

    public func saveBuildKitConfiguration(_ configuration: BuildKitConfiguration) throws {
        let location = StateLocation.buildKitConfiguration
        let data = try encode(configuration)
        try writeAtomically(data, to: try documentURL(for: location), location: location)
    }

    public func loadBuildKitConfiguration() throws -> BuildKitConfiguration {
        let location = StateLocation.buildKitConfiguration
        let destination = try documentURL(for: location)
        try ensureParentDirectory(for: location)
        return try loadConfiguration(
            BuildKitConfiguration.self,
            location: location,
            destination: destination
        )
    }

    public func deleteBuildKitConfiguration() throws {
        let location = StateLocation.buildKitConfiguration
        let destination = try documentURL(for: location)
        try ensureParentDirectory(for: location)
        guard try itemKind(at: destination) != .missing else {
            throw StateStoreError.missing(location)
        }
        guard try itemKind(at: destination) == .regular else {
            throw StateStoreError.fileSystem(.remove)
        }
        try removeItem(at: destination, operation: .remove)
        try removeTemporaryFileIfPresent(for: destination)
        try synchronizeDirectory(containing: destination)
    }

    fileprivate static func isSafePathComponent(_ value: String) -> Bool {
        let scalars = value.unicodeScalars
        guard !scalars.isEmpty, value != ".", value != "..", scalars.count <= 240 else {
            return false
        }
        return scalars.allSatisfy { scalar in
            switch scalar.value {
            case 48...57, 65...90, 97...122, 45, 46, 95:
                true
            default:
                false
            }
        }
    }

    private func documentURL(for location: StateLocation) throws -> URL {
        guard rootURL.isFileURL, !rootURL.path.isEmpty else {
            throw StateStoreError.invalidRoot
        }
        guard Self.isSafePathComponent(location.pathComponent) else {
            throw StateStoreError.invalidPathComponent
        }
        if case let .image(reference) = location, reference.rawValue.isEmpty {
            throw StateStoreError.invalidPathComponent
        }

        if let directory = location.directory {
            return stateURL
                .appendingPathComponent(directory.rawValue, isDirectory: true)
                .appendingPathComponent(location.fileName, isDirectory: false)
        }

        return buildKitURL.appendingPathComponent(location.fileName, isDirectory: false)
    }

    private func recordDirectory<Record: PersistedStateRecord>(for _: Record.Type) throws -> URL {
        let directory = Record.stateDirectory
        try ensureDirectory(at: stateURL)
        let url = stateURL.appendingPathComponent(directory.rawValue, isDirectory: true)
        try ensureDirectory(at: url)
        return url
    }

    private func directoryKind<Record: PersistedStateRecord>(for _: Record.Type) throws -> StateDirectory {
        Record.stateDirectory
    }

    private func loadRecord<Record: PersistedStateRecord>(
        _ type: Record.Type,
        key: Record.Key,
        location: StateLocation,
        destination: URL
    ) throws -> Record {
        let temporary = temporaryURL(for: destination)

        switch try itemKind(at: destination) {
        case .regular:
            do {
                let value = try decode(type, from: destination, location: location)
                guard value.stateKey == key else {
                    throw StateStoreError.recordKeyMismatch(location)
                }
                try removeTemporaryFileIfPresent(for: destination)
                return value
            } catch let error as StateStoreError {
                guard case .corrupt = error, try itemKind(at: temporary) == .regular else {
                    throw error
                }
                return try recoverRecordFromTemporary(
                    type,
                    key: key,
                    location: location,
                    destination: destination,
                    temporary: temporary
                )
            } catch {
                guard try itemKind(at: temporary) == .regular else {
                    throw StateStoreError.corrupt(location)
                }
                return try recoverRecordFromTemporary(
                    type,
                    key: key,
                    location: location,
                    destination: destination,
                    temporary: temporary
                )
            }

        case .missing:
            guard try itemKind(at: temporary) == .regular else {
                throw StateStoreError.missing(location)
            }
            return try recoverRecordFromTemporary(
                type,
                key: key,
                location: location,
                destination: destination,
                temporary: temporary
            )

        case .symbolicLink, .directory, .other:
            throw StateStoreError.fileSystem(.read)
        }
    }

    private func recoverRecordFromTemporary<Record: PersistedStateRecord>(
        _ type: Record.Type,
        key: Record.Key,
        location: StateLocation,
        destination: URL,
        temporary: URL
    ) throws -> Record {
        let value: Record
        do {
            value = try decode(type, from: temporary, location: location)
        } catch {
            try removeItem(at: temporary, operation: .remove)
            throw StateStoreError.recoveryFailed(location)
        }

        guard value.stateKey == key else {
            try removeItem(at: temporary, operation: .remove)
            throw StateStoreError.recordKeyMismatch(location)
        }

        try promoteTemporary(temporary, to: destination, location: location)
        return value
    }

    private func loadConfiguration<Value: Decodable>(
        _: Value.Type,
        location: StateLocation,
        destination: URL
    ) throws -> Value {
        let temporary = temporaryURL(for: destination)

        switch try itemKind(at: destination) {
        case .regular:
            do {
                let value = try decode(Value.self, from: destination, location: location)
                try removeTemporaryFileIfPresent(for: destination)
                return value
            } catch {
                guard try itemKind(at: temporary) == .regular else {
                    throw StateStoreError.corrupt(location)
                }
                return try recoverConfigurationFromTemporary(
                    Value.self,
                    location: location,
                    destination: destination,
                    temporary: temporary
                )
            }

        case .missing:
            guard try itemKind(at: temporary) == .regular else {
                throw StateStoreError.missing(location)
            }
            return try recoverConfigurationFromTemporary(
                Value.self,
                location: location,
                destination: destination,
                temporary: temporary
            )

        case .symbolicLink, .directory, .other:
            throw StateStoreError.fileSystem(.read)
        }
    }

    private func recoverConfigurationFromTemporary<Value: Decodable>(
        _: Value.Type,
        location: StateLocation,
        destination: URL,
        temporary: URL
    ) throws -> Value {
        let value: Value
        do {
            value = try decode(Value.self, from: temporary, location: location)
        } catch {
            try removeItem(at: temporary, operation: .remove)
            throw StateStoreError.recoveryFailed(location)
        }
        try promoteTemporary(temporary, to: destination, location: location)
        return value
    }

    private func loadRecordFromCandidate<Record: PersistedStateRecord>(
        _: Record.Type,
        destination: URL
    ) throws -> Record {
        let kind = try directoryKind(for: Record.self)
        guard try itemKind(at: destination) == .regular else {
            throw StateStoreError.fileSystem(.read)
        }
        do {
            return try decode(Record.self, from: destination, location: nil)
        } catch {
            let temporary = temporaryURL(for: destination)
            guard try itemKind(at: temporary) == .regular else {
                throw StateStoreError.corruptDirectory(kind)
            }
            do {
                let value = try decode(Record.self, from: temporary, location: nil)
                let location = Record.stateLocation(for: value.stateKey)
                let expectedDestination = try documentURL(for: location)
                guard expectedDestination.standardizedFileURL == destination.standardizedFileURL else {
                    throw StateStoreError.recordKeyMismatch(location)
                }
                try promoteTemporary(temporary, to: destination, location: location)
                return value
            } catch let error as StateStoreError {
                try? removeItem(at: temporary, operation: .remove)
                throw error
            } catch {
                try? removeItem(at: temporary, operation: .remove)
                throw StateStoreError.corruptDirectory(kind)
            }
        }
    }

    private func writeAtomically(
        _ data: Data,
        to destination: URL,
        location: StateLocation
    ) throws {
        try ensureRootDirectory()
        guard let directory = location.directory else {
            try ensureDirectory(at: buildKitURL)
            try writeAtomically(data, to: destination, in: buildKitURL)
            return
        }
        let directoryURL = stateURL.appendingPathComponent(directory.rawValue, isDirectory: true)
        try ensureDirectory(at: stateURL)
        try ensureDirectory(at: directoryURL)
        try writeAtomically(data, to: destination, in: directoryURL)
    }

    private func writeAtomically(
        _ data: Data,
        to destination: URL,
        in directory: URL
    ) throws {
        guard try itemKind(at: destination) != .symbolicLink else {
            throw StateStoreError.fileSystem(.write)
        }

        let temporary = temporaryURL(for: destination)
        guard try itemKind(at: temporary) != .symbolicLink else {
            throw StateStoreError.fileSystem(.write)
        }

        do {
            try data.write(to: temporary, options: [])
            try synchronizeFile(at: temporary)
        } catch {
            throw StateStoreError.fileSystem(.write)
        }

        do {
            switch try itemKind(at: destination) {
            case .regular:
                _ = try FileManager.default.replaceItemAt(
                    destination,
                    withItemAt: temporary,
                    backupItemName: nil,
                    options: []
                )
            case .missing:
                try FileManager.default.moveItem(at: temporary, to: destination)
            case .symbolicLink, .directory, .other:
                throw StateStoreError.fileSystem(.replace)
            }
            try synchronizeDirectory(at: directory)
        } catch let error as StateStoreError {
            throw error
        } catch {
            throw StateStoreError.fileSystem(.replace)
        }

    }

    private func promoteTemporary(
        _ temporary: URL,
        to destination: URL,
        location: StateLocation
    ) throws {
        guard try itemKind(at: temporary) == .regular else {
            throw StateStoreError.recoveryFailed(location)
        }

        do {
            switch try itemKind(at: destination) {
            case .regular:
                _ = try FileManager.default.replaceItemAt(
                    destination,
                    withItemAt: temporary,
                    backupItemName: nil,
                    options: []
                )
            case .missing:
                try FileManager.default.moveItem(at: temporary, to: destination)
            case .symbolicLink, .directory, .other:
                throw StateStoreError.recoveryFailed(location)
            }
            try synchronizeDirectory(containing: destination)
        } catch let error as StateStoreError {
            throw error
        } catch {
            throw StateStoreError.recoveryFailed(location)
        }
    }

    private func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            return try encoder.encode(value)
        } catch {
            throw StateStoreError.fileSystem(.write)
        }
    }

    private func decode<Value: Decodable>(
        _: Value.Type,
        from url: URL,
        location: StateLocation?
    ) throws -> Value {
        do {
            return try JSONDecoder().decode(Value.self, from: Data(contentsOf: url))
        } catch {
            if let location {
                throw StateStoreError.corrupt(location)
            }
            throw StateStoreError.corruptDirectory(.containers)
        }
    }

    private func ensureParentDirectory(for location: StateLocation) throws {
        try ensureRootDirectory()
        if let directory = location.directory {
            try ensureDirectory(at: stateURL)
            try ensureDirectory(at: stateURL.appendingPathComponent(directory.rawValue, isDirectory: true))
        } else {
            try ensureDirectory(at: buildKitURL)
        }
    }

    private func ensureDirectory(at url: URL) throws {
        switch try itemKind(at: url) {
        case .directory:
            return
        case .missing:
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            } catch {
                throw StateStoreError.fileSystem(.createDirectory)
            }
        case .symbolicLink, .regular, .other:
            throw StateStoreError.fileSystem(.createDirectory)
        }
    }

    private func ensureRootDirectory() throws {
        guard rootURL.isFileURL, !rootURL.path.isEmpty else {
            throw StateStoreError.invalidRoot
        }
        try ensureDirectory(at: rootURL)
    }

    private func contentsOfDirectory(
        at url: URL,
        operation: StateStoreOperation
    ) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw StateStoreError.fileSystem(operation)
        }
    }

    private func removeTemporaryFileIfPresent(for destination: URL) throws {
        let temporary = temporaryURL(for: destination)
        guard try itemKind(at: temporary) != .missing else { return }
        guard try itemKind(at: temporary) == .regular else {
            throw StateStoreError.fileSystem(.remove)
        }
        try removeItem(at: temporary, operation: .remove)
    }

    private func removeItem(at url: URL, operation: StateStoreOperation) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw StateStoreError.fileSystem(operation)
        }
    }

    private func temporaryURL(for destination: URL) -> URL {
        destination.appendingPathExtension("tmp")
    }

    private func itemKind(at url: URL) throws -> ItemKind {
        let fileManager = FileManager.default
        if (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil {
            return .symbolicLink
        }
        guard fileManager.fileExists(atPath: url.path) else { return .missing }
        do {
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            guard let type = attributes[.type] as? FileAttributeType else {
                return .other
            }
            switch type {
            case .typeDirectory: return .directory
            case .typeRegular: return .regular
            default: return .other
            }
        } catch {
            throw StateStoreError.fileSystem(.read)
        }
    }

    private func synchronizeFile(at url: URL) throws {
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: url)
        } catch {
            throw StateStoreError.fileSystem(.synchronize)
        }
        defer { try? handle.close() }
        do {
            try handle.synchronize()
        } catch {
            throw StateStoreError.fileSystem(.synchronize)
        }
    }

    private func synchronizeDirectory(containing url: URL) throws {
        try synchronizeDirectory(at: url.deletingLastPathComponent())
    }

    private func synchronizeDirectory(at url: URL) throws {
        // Directory fsync is deliberately kept behind Foundation's handle API;
        // the package is macOS-only and this avoids exposing platform-specific
        // descriptor types in the store's public contract.
        do {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.synchronize()
        } catch {
            // APFS may reject opening a directory for writing even though the
            // file replacement itself succeeded. The file is already flushed;
            // do not turn a successful atomic commit into a false failure.
        }
    }
}

private enum ItemKind: Equatable, Sendable {
    case missing
    case regular
    case directory
    case symbolicLink
    case other
}
