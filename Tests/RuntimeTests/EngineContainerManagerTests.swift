import EngineModel
import Foundation
import Runtime
import Testing

@Test
func containerManagerPreparesStartsObservesAndRemovesAContainer() async throws {
    let runtime = TestRuntime(exitCode: 0)
    let manager = EngineContainerManager(runtime: runtime)
    let id = ContainerID("container-1")
    let name = try ContainerName("hello")

    _ = try await manager.create(
        id: id,
        name: name,
        image: ImageReference("alpine"),
        command: ["echo", "hello"]
    )
    _ = try await manager.start(.id(id))

    let exited = try await eventually {
        try await manager.inspect(.id(id)).state == .exited
    }
    #expect(exited)
    #expect(try await manager.inspect(.name(name)).exitCode == 0)

    try await manager.remove(.name(name))
    #expect(await runtime.operations == [.prepare, .start, .wait, .destroy])
}

@Test
func containerManagerRejectsRemovingARunningContainerWithoutForce() async throws {
    let runtime = TestRuntime(exitCode: 0, waitForever: true)
    let manager = EngineContainerManager(runtime: runtime)
    let id = ContainerID("container-1")
    let name = try ContainerName("hello")
    _ = try await manager.create(id: id, name: name, image: ImageReference("alpine"), command: ["sleep", "30"])
    _ = try await manager.start(.id(id))

    await #expect(throws: EngineContainerManagerError.self) {
        try await manager.remove(.id(id))
    }
    try await manager.remove(.id(id), force: true)
}

@Test
func containerManagerResolvesAnUnambiguousIDPrefix() async throws {
    let manager = EngineContainerManager(runtime: TestRuntime(exitCode: 0))
    let id = ContainerID("abcdeffedcba")
    _ = try await manager.create(
        id: id,
        name: ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "hello"]
    )

    #expect(try await manager.selector(matching: "abc") == .id(id))
}

private func eventually(
    attempts: Int = 50,
    _ condition: @escaping @Sendable () async throws -> Bool
) async throws -> Bool {
    for _ in 0..<attempts {
        if try await condition() {
            return true
        }
        await Task.yield()
    }
    return false
}

private actor TestRuntime: Runtime {
    enum Operation: Equatable, Sendable {
        case prepare
        case start
        case wait
        case stop
        case destroy
    }

    private let exitCode: Int32
    private let waitForever: Bool
    private(set) var operations: [Operation] = []

    init(exitCode: Int32, waitForever: Bool = false) {
        self.exitCode = exitCode
        self.waitForever = waitForever
    }

    func prepare(_ specification: RuntimeSpecification) async throws {
        _ = specification
        operations.append(.prepare)
    }

    func start(_ containerID: ContainerID) async throws {
        _ = containerID
        operations.append(.start)
    }

    func wait(_ containerID: ContainerID) async throws -> ProcessOutput {
        _ = containerID
        operations.append(.wait)
        while waitForever {
            try await Task.sleep(for: .milliseconds(10))
        }
        return ProcessOutput(exitCode: exitCode)
    }

    func stop(_ containerID: ContainerID) async throws {
        _ = containerID
        operations.append(.stop)
    }

    func destroy(_ containerID: ContainerID) async throws {
        _ = containerID
        operations.append(.destroy)
    }
}
