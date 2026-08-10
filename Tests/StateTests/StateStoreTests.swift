import EngineModel
import Build
import Foundation
import State
import Testing

@Test
func stateStoreRoundTripsTypedEngineRecordsAndBuildKitConfiguration() async throws {
    let rootURL = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let store = StateStore(rootURL: rootURL)
    let container = try ContainerRecord(
        id: ContainerID("container-1"),
        name: try ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "hello"]
    )
    let network = try NetworkRecord(
        id: NetworkID("network-1"),
        name: try NetworkName("development"),
        subnet: try IPv4Subnet(cidr: "10.24.0.0/29"),
        labels: NetworkLabels(["project": "strudel"])
    )
    let volume = VolumeRecord(
        name: VolumeName("postgres-data"),
        mountPath: "/var/lib/postgresql/data"
    )
    let configuration = BuildKitConfiguration(
        identifier: try BuildKitVMIdentifier("buildkit-v1"),
        publicSocket: try BuildKitSocketPath(path: "/tmp/strudel-buildkit.sock"),
        stateDirectory: try BuildKitStateDirectory(path: "/tmp/strudel-buildkit")
    )

    try await store.save(container)
    try await store.save(network)
    try await store.save(volume)
    try await store.saveBuildKitConfiguration(configuration)

    #expect(try await store.load(ContainerRecord.self, for: container.id) == container)
    #expect(try await store.load(NetworkRecord.self, for: network.id) == network)
    #expect(try await store.load(VolumeRecord.self, for: volume.name) == volume)
    #expect(try await store.loadBuildKitConfiguration() == configuration)
}

@Test
func stateStoreUsesDeterministicNamespacesAndAtomicallyReplacesRecords() async throws {
    let rootURL = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let store = StateStore(rootURL: rootURL)
    let first = try ContainerRecord(
        id: ContainerID("container-1"),
        name: try ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "first"]
    )
    let second = try ContainerRecord(
        id: first.id,
        name: first.name,
        image: first.image,
        command: ["echo", "second"]
    )

    try await store.save(first)
    try await store.save(second)

    let destination = try await store.url(for: .container(first.id))
    let expected = rootURL
        .appendingPathComponent("state", isDirectory: true)
        .appendingPathComponent("containers", isDirectory: true)
        .appendingPathComponent("container-1.json")
    #expect(destination == expected)
    #expect(try await store.load(ContainerRecord.self, for: first.id) == second)
    #expect(FileManager.default.fileExists(atPath: destination.path))
    #expect(!FileManager.default.fileExists(atPath: destination.appendingPathExtension("tmp").path))

    let listed = try await store.list(ContainerRecord.self)
    #expect(listed == [second])
}

@Test
func stateStoreListsAnEmptyNamespaceOnAFreshRoot() async throws {
    let rootURL = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let store = StateStore(rootURL: rootURL)

    #expect(try await store.list(NetworkRecord.self).isEmpty)
    #expect(
        FileManager.default.fileExists(
            atPath: rootURL
                .appendingPathComponent("state", isDirectory: true)
                .appendingPathComponent("networks", isDirectory: true)
                .path
        )
    )
}

@Test
func stateStorePromotesAValidTemporaryRecordAfterInterruptedWrite() async throws {
    let rootURL = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let store = StateStore(rootURL: rootURL)
    let record = try ContainerRecord(
        id: ContainerID("container-1"),
        name: try ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "recovered"]
    )
    let destination = try await store.url(for: .container(record.id))
    let temporary = destination.appendingPathExtension("tmp")
    try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try JSONEncoder().encode(record).write(to: temporary)

    #expect(try await store.load(ContainerRecord.self, for: record.id) == record)
    #expect(FileManager.default.fileExists(atPath: destination.path))
    #expect(!FileManager.default.fileExists(atPath: temporary.path))
}

@Test
func stateStoreKeepsDurableRecordWhenTemporaryRecoveryDataIsInvalid() async throws {
    let rootURL = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let store = StateStore(rootURL: rootURL)
    let record = try ContainerRecord(
        id: ContainerID("container-1"),
        name: try ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "durable"]
    )
    try await store.save(record)

    let destination = try await store.url(for: .container(record.id))
    let temporary = destination.appendingPathExtension("tmp")
    try Data("{ not valid JSON".utf8).write(to: temporary)

    #expect(try await store.load(ContainerRecord.self, for: record.id) == record)
    #expect(!FileManager.default.fileExists(atPath: temporary.path))
}

@Test
func stateStoreRecoversNewRecordWhenDurableDestinationIsCorrupt() async throws {
    let rootURL = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let store = StateStore(rootURL: rootURL)
    let record = try ContainerRecord(
        id: ContainerID("container-1"),
        name: try ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "new"]
    )
    let destination = try await store.url(for: .container(record.id))
    let temporary = destination.appendingPathExtension("tmp")
    try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data("{ corrupt durable record".utf8).write(to: destination)
    try JSONEncoder().encode(record).write(to: temporary)

    #expect(try await store.load(ContainerRecord.self, for: record.id) == record)
    #expect(!FileManager.default.fileExists(atPath: temporary.path))
}

@Test(arguments: ["../escape", "../../escape", "/tmp/escape", "", ".", ".."])
func stateStoreRejectsPathTraversalAndUnsafeRecordNames(_ name: String) async throws {
    let rootURL = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let store = StateStore(rootURL: rootURL)
    let record = try ContainerRecord(
        id: ContainerID(name),
        name: try ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "hello"]
    )

    await #expect(throws: StateStoreError.invalidPathComponent) {
        try await store.save(record)
    }
    #expect(!FileManager.default.fileExists(atPath: rootURL.appendingPathComponent("state").path))
}

@Test
func stateStoreReportsMissingAndCorruptDocumentsByTypedLocation() async throws {
    let rootURL = try temporaryStateRoot()
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let store = StateStore(rootURL: rootURL)
    let id = ContainerID("missing")
    await #expect(throws: StateStoreError.missing(.container(id))) {
        try await store.load(ContainerRecord.self, for: id)
    }

    let destination = try await store.url(for: .container(id))
    try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data("{ corrupt".utf8).write(to: destination)
    await #expect(throws: StateStoreError.corrupt(.container(id))) {
        try await store.load(ContainerRecord.self, for: id)
    }
}

private func temporaryStateRoot() throws -> URL {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("strudel-state-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
    return rootURL
}
