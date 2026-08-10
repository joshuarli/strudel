import Foundation

/// An atomic whole-catalog persistence boundary. Implementations must leave
/// the previous catalog intact if `replace(_:)` throws; this contract lets the
/// manager coordinate metadata with local-directory operations without
/// depending on a particular state-store module.
public protocol VolumeCatalogPersistence: Sendable {
    func load() async throws -> VolumeCatalog
    func replace(_ catalog: VolumeCatalog) async throws
}

/// File-backed local-driver metadata. The catalog is replaced through a
/// sibling temporary file and an atomic filesystem replacement, matching the
/// durability convention already used by `StateStore`.
public actor LocalVolumeMetadataStore: VolumeCatalogPersistence {
    public let rootURL: URL

    private var catalogURL: URL {
        rootURL.appendingPathComponent("volume-catalog.json", isDirectory: false)
    }

    public init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    public func load() throws -> VolumeCatalog {
        try ensureRootDirectory()
        guard FileManager.default.fileExists(atPath: catalogURL.path) else {
            return try VolumeCatalog()
        }

        do {
            return try JSONDecoder().decode(VolumeCatalog.self, from: Data(contentsOf: catalogURL))
        } catch {
            throw VolumePersistenceError.corruptMetadata
        }
    }

    public func replace(_ catalog: VolumeCatalog) throws {
        try ensureRootDirectory()
        let data: Data
        do {
            data = try JSONEncoder().encode(catalog)
        } catch {
            throw VolumePersistenceError.unableToEncodeMetadata
        }

        let temporaryURL = rootURL.appendingPathComponent(
            ".volume-catalog-\(UUID().uuidString).tmp",
            isDirectory: false
        )
        defer { try? FileManager.default.removeItem(at: temporaryURL) }

        do {
            try data.write(to: temporaryURL, options: .atomic)
            if FileManager.default.fileExists(atPath: catalogURL.path) {
                _ = try FileManager.default.replaceItemAt(catalogURL, withItemAt: temporaryURL)
            } else {
                try FileManager.default.moveItem(at: temporaryURL, to: catalogURL)
            }
        } catch {
            throw VolumePersistenceError.atomicReplacementFailed
        }
    }

    private func ensureRootDirectory() throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)

        guard (try? rootURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw VolumePersistenceError.invalidRoot
        }
    }
}

public enum VolumePersistenceError: Error, Equatable, Sendable {
    case invalidRoot
    case corruptMetadata
    case unableToEncodeMetadata
    case atomicReplacementFailed
}
