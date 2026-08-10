import EngineModel
import Foundation
import State
import Testing

@Test
func stateStoreSavesAndLoadsRecords() async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("strudel-state-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let store = StateStore(rootURL: rootURL)
    let record = try ContainerRecord(
        id: ContainerID("container-1"),
        name: ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "hello"]
    )

    try await store.save(record, named: "container-1")
    let loaded = try await store.load(ContainerRecord.self, named: "container-1")

    #expect(loaded == record)
}
