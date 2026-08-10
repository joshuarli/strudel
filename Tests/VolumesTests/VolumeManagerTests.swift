import Foundation
import Testing
import Volumes

@Test
func localVolumeNameAndDriverValidationRejectFilesystemAmbiguity() {
    #expect(throws: LocalVolumeNameError.self) {
        _ = try LocalVolumeName("")
    }
    #expect(throws: LocalVolumeNameError.self) {
        _ = try LocalVolumeName("../outside")
    }
    #expect(throws: LocalVolumeNameError.self) {
        _ = try LocalVolumeName("contains/slash")
    }
    #expect(throws: LocalVolumeNameError.self) {
        _ = try LocalVolumeName(String(repeating: "a", count: 256))
    }
    #expect(throws: VolumeDriverError.self) {
        _ = try VolumeDriver("nfs")
    }
}

@Test
func localVolumePersistsItsTypedPathAndSurvivesManagerRecreation() async throws {
    let root = temporaryVolumeRoot()
    defer { try? FileManager.default.removeItem(at: root) }

    let name = try LocalVolumeName("postgres-data")
    let manager = VolumeManager(rootURL: root)
    let created = try await manager.create(name: name)

    let expectedPath = root
        .appendingPathComponent("volumes", isDirectory: true)
        .appendingPathComponent("postgres-data", isDirectory: true)
        .standardizedFileURL
    #expect(created.driver == .local)
    #expect(created.mountPath.url == expectedPath)
    #expect(FileManager.default.fileExists(atPath: expectedPath.path))

    let recreatedManager = VolumeManager(rootURL: root)
    let loaded = try #require(try await recreatedManager.localVolume(named: name))
    #expect(loaded == created)

    let mount = try await recreatedManager.namedVolumeMount(
        name,
        destination: try ContainerPath("/var/lib/postgresql/data"),
        readOnly: false
    )
    #expect(mount.volume == name)
    #expect(mount.source == created.mountPath)
}

@Test
func ensureReusesExistingLocalVolumeAndRemoveDeletesDataAndMetadata() async throws {
    let root = temporaryVolumeRoot()
    defer { try? FileManager.default.removeItem(at: root) }

    let name = try LocalVolumeName("cache")
    let manager = VolumeManager(rootURL: root)
    let first = try await manager.ensure(name: name)
    let second = try await manager.ensure(name: name)
    #expect(second == first)

    let marker = first.mountPath.url.appendingPathComponent("marker", isDirectory: false)
    try Data("persistent".utf8).write(to: marker)
    try await manager.remove(name)

    #expect(!FileManager.default.fileExists(atPath: first.mountPath.path))
    #expect(try await manager.localVolume(named: name) == nil)
    let recreatedManager = VolumeManager(rootURL: root)
    #expect(try await recreatedManager.localVolume(named: name) == nil)
}

@Test
func failedAtomicCatalogReplacementRollsBackNewStorageDirectory() async throws {
    let root = temporaryVolumeRoot()
    defer { try? FileManager.default.removeItem(at: root) }

    let persistence = RecordingPersistence()
    await persistence.failNextReplacement()
    let manager = VolumeManager(rootURL: root, persistence: persistence)
    let name = try LocalVolumeName("rollback")

    await #expect(throws: PersistenceTestError.self) {
        _ = try await manager.create(name: name)
    }

    let path = root
        .appendingPathComponent("volumes", isDirectory: true)
        .appendingPathComponent(name.rawValue, isDirectory: true)
    #expect(!FileManager.default.fileExists(atPath: path.path))
    #expect(try await manager.localVolume(named: name) == nil)
}

private func temporaryVolumeRoot() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("strudel-volumes-\(UUID().uuidString)", isDirectory: true)
}

private enum PersistenceTestError: Error, Equatable, Sendable {
    case failed
}

private actor RecordingPersistence: VolumeCatalogPersistence {
    private var catalog = try! VolumeCatalog()
    private var shouldFailNextReplacement = false

    func load() async throws -> VolumeCatalog {
        catalog
    }

    func replace(_ catalog: VolumeCatalog) async throws {
        if shouldFailNextReplacement {
            shouldFailNextReplacement = false
            throw PersistenceTestError.failed
        }
        self.catalog = catalog
    }

    func failNextReplacement() {
        shouldFailNextReplacement = true
    }
}
