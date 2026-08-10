import EngineModel
import Foundation

/// Authoritative named-volume state and local-driver storage coordination.
///
/// The manager owns Docker identities and the durable catalog. Apple
/// Containerization integration should consume `NamedVolumeMount` and
/// `BindMount` from this boundary; it must not derive host paths itself.
public actor VolumeManager {
    public let rootURL: URL

    private let persistence: any VolumeCatalogPersistence
    private var catalog: VolumeCatalog?

    public init(
        rootURL: URL = VolumeManager.defaultRootURL,
        persistence: (any VolumeCatalogPersistence)? = nil
    ) {
        self.rootURL = rootURL.standardizedFileURL
        self.persistence = persistence ?? LocalVolumeMetadataStore(rootURL: rootURL)
    }

    public static var defaultRootURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return base
            .appendingPathComponent("strudel", isDirectory: true)
            .appendingPathComponent("volumes", isDirectory: true)
    }

    @discardableResult
    public func create(
        name: LocalVolumeName,
        driver: VolumeDriver = .local,
        labels: VolumeLabels = VolumeLabels()
    ) async throws -> LocalVolumeRecord {
        guard driver == .local else {
            // This is currently unreachable by construction, but keeps the
            // invariant explicit if the enum gains another case later.
            throw VolumeManagerError.unsupportedDriver(driver)
        }

        let current = try await loadedCatalog()
        guard current.volume(named: name) == nil else {
            throw VolumeManagerError.nameInUse(name)
        }

        let mountPath = try volumePath(for: name)
        try prepareStorageDirectory(at: mountPath)
        let record = LocalVolumeRecord(
            name: name,
            driver: driver,
            mountPath: mountPath,
            labels: labels
        )
        let next = try current.adding(record)

        do {
            try await persistence.replace(next)
        } catch {
            try? FileManager.default.removeItem(at: mountPath.url)
            throw error
        }

        catalog = next
        return record
    }

    /// Idempotent creation for Compose-style project declarations. An
    /// existing name is reused only after its driver and durable path have
    /// been validated by the catalog load.
    public func ensure(
        name: LocalVolumeName,
        driver: VolumeDriver = .local,
        labels: VolumeLabels = VolumeLabels()
    ) async throws -> LocalVolumeRecord {
        let current = try await loadedCatalog()
        if let existing = current.volume(named: name) {
            guard existing.driver == driver else {
                throw VolumeManagerError.driverMismatch(name: name, existing: existing.driver, requested: driver)
            }
            return existing
        }
        return try await create(name: name, driver: driver, labels: labels)
    }

    public func localVolume(named name: LocalVolumeName) async throws -> LocalVolumeRecord? {
        let current = try await loadedCatalog()
        return current.volume(named: name)
    }

    public func allVolumes() async throws -> [LocalVolumeRecord] {
        let current = try await loadedCatalog()
        return current.volumes
    }

    public func remove(_ name: LocalVolumeName) async throws {
        let current = try await loadedCatalog()
        guard current.volume(named: name) != nil else {
            throw VolumeManagerError.notFound(name)
        }

        let mountPath = try volumePath(for: name)
        let next = try current.removing(name)
        let fileManager = FileManager.default
        let tombstone = rootURL
            .appendingPathComponent(".volume-removal-\(UUID().uuidString)", isDirectory: true)
        var movedStorage = false

        if fileManager.fileExists(atPath: mountPath.path) {
            guard !mountPath.isSymbolicLink(using: fileManager) else {
                throw VolumeManagerError.storagePathIsSymbolicLink(mountPath)
            }
            do {
                try fileManager.moveItem(at: mountPath.url, to: tombstone)
                movedStorage = true
            } catch {
                throw VolumeManagerError.storageRemovalFailed(mountPath)
            }
        }

        do {
            try await persistence.replace(next)
        } catch {
            if movedStorage {
                try? fileManager.moveItem(at: tombstone, to: mountPath.url)
            }
            throw error
        }

        catalog = next
        if movedStorage {
            // Metadata is now durably absent. Cleanup failure does not restore
            // a Docker-visible volume, but it remains an explicit error rather
            // than silently claiming that all bytes were removed.
            do {
                try fileManager.removeItem(at: tombstone)
            } catch {
                throw VolumeManagerError.storageCleanupFailed(try HostPath(tombstone))
            }
        }
    }

    public func namedVolumeMount(
        _ name: LocalVolumeName,
        destination: ContainerPath,
        readOnly: Bool = false
    ) async throws -> NamedVolumeMount {
        guard let volume = try await localVolume(named: name) else {
            throw VolumeManagerError.notFound(name)
        }
        return NamedVolumeMount(
            volume: volume.name,
            source: volume.mountPath,
            destination: destination,
            readOnly: readOnly
        )
    }

    public func bindMount(
        source: HostPath,
        destination: ContainerPath,
        readOnly: Bool = false
    ) throws -> BindMount {
        let mount = BindMount(source: source, destination: destination, readOnly: readOnly)
        try mount.validateSource()
        return mount
    }

    private func loadedCatalog() async throws -> VolumeCatalog {
        if let catalog {
            return catalog
        }
        let loaded = try await persistence.load()
        try validateLoadedCatalog(loaded)
        catalog = loaded
        return loaded
    }

    private func volumePath(for name: LocalVolumeName) throws -> HostPath {
        let root = try HostPath(rootURL)
        let volumesDirectory = try HostPath(
            rootURL.appendingPathComponent("volumes", isDirectory: true)
        )
        let path = try HostPath(
            volumesDirectory.url.appendingPathComponent(name.rawValue, isDirectory: true)
        )
        guard volumesDirectory.isDescendant(of: root), path.isDescendant(of: root) else {
            throw VolumeManagerError.storagePathEscapesRoot(path)
        }
        return path
    }

    private func validateLoadedCatalog(_ catalog: VolumeCatalog) throws {
        for volume in catalog.volumes {
            guard volume.driver == .local else {
                throw VolumeManagerError.unsupportedDriver(volume.driver)
            }
            let expectedPath = try volumePath(for: volume.name)
            guard volume.mountPath == expectedPath else {
                throw VolumeManagerError.persistedPathMismatch(
                    name: volume.name,
                    expected: expectedPath,
                    actual: volume.mountPath
                )
            }
        }
    }

    private func prepareStorageDirectory(at path: HostPath) throws {
        let fileManager = FileManager.default
        let root = try HostPath(rootURL)
        let volumesDirectory = try HostPath(
            rootURL.appendingPathComponent("volumes", isDirectory: true)
        )

        try ensureDirectory(root, using: fileManager)
        try ensureDirectory(volumesDirectory, using: fileManager)
        guard !fileManager.fileExists(atPath: path.path) else {
            if path.isSymbolicLink(using: fileManager) {
                throw VolumeManagerError.storagePathIsSymbolicLink(path)
            }
            throw VolumeManagerError.storagePathAlreadyExists(path)
        }
        try fileManager.createDirectory(at: path.url, withIntermediateDirectories: false)
    }

    private func ensureDirectory(_ path: HostPath, using fileManager: FileManager) throws {
        if fileManager.fileExists(atPath: path.path) {
            guard !path.isSymbolicLink(using: fileManager) else {
                throw VolumeManagerError.storagePathIsSymbolicLink(path)
            }
            guard (try? path.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                throw VolumeManagerError.storagePathNotDirectory(path)
            }
            return
        }
        try fileManager.createDirectory(at: path.url, withIntermediateDirectories: true)
    }
}

public enum VolumeManagerError: Error, Equatable, Sendable {
    case nameInUse(LocalVolumeName)
    case notFound(LocalVolumeName)
    case unsupportedDriver(VolumeDriver)
    case driverMismatch(name: LocalVolumeName, existing: VolumeDriver, requested: VolumeDriver)
    case storagePathEscapesRoot(HostPath)
    case storagePathAlreadyExists(HostPath)
    case storagePathIsSymbolicLink(HostPath)
    case storagePathNotDirectory(HostPath)
    case storageRemovalFailed(HostPath)
    case storageCleanupFailed(HostPath)
    case persistedPathMismatch(name: LocalVolumeName, expected: HostPath, actual: HostPath)
}
