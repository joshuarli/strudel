import EngineModel
import Testing

@Test
func containerRecordStartsCreated() {
    let record = ContainerRecord(
        id: ContainerID("container-1"),
        name: "hello",
        image: ImageReference("alpine"),
        command: ["echo", "hello"]
    )

    #expect(record.state == .created)
    #expect(record.image == ImageReference("alpine"))
}
