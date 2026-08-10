import EngineModel
import Foundation
import Testing

@Test
func containerRecordStartsCreated() throws {
    let record = try ContainerRecord(
        id: ContainerID("container-1"),
        name: ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "hello"]
    )

    #expect(record.state == .created)
    #expect(record.image == ImageReference("alpine"))
}

@Test
func containerRecordOnlyAllowsLifecycleTransitionsThatPreserveDockerState() throws {
    var record = try ContainerRecord(
        id: ContainerID("container-1"),
        name: ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "hello"]
    )

    try record.markRunning(at: Date(timeIntervalSince1970: 1))
    try record.markExited(code: 0, at: Date(timeIntervalSince1970: 2))

    #expect(record.state == .exited)
    #expect(record.exitCode == 0)
    #expect(record.startedAt == Date(timeIntervalSince1970: 1))
    #expect(record.finishedAt == Date(timeIntervalSince1970: 2))
    #expect(throws: ContainerStateTransitionError.self) {
        try record.markExited(code: 1, at: .now)
    }
}

@Test
func containerRecordRejectsImpossiblePersistedLifecycleMetadata() throws {
    let record = try ContainerRecord(
        id: ContainerID("container-1"),
        name: ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "hello"]
    )
    var persisted = try #require(
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any]
    )
    persisted["state"] = "running"

    #expect(throws: ContainerRecordError.self) {
        _ = try JSONDecoder().decode(
            ContainerRecord.self,
            from: JSONSerialization.data(withJSONObject: persisted)
        )
    }
}

@Test(arguments: ["", "/", "two words", "contains/slash"])
func containerNameRejectsValuesThatCannotBeDockerNames(value: String) {
    #expect(throws: ContainerNameError.self) {
        _ = try ContainerName(value)
    }
}
