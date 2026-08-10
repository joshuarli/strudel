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

@Test
func containerManagerReturnsCapturedLogsByContainerSelector() async throws {
    let chunks = [
        ProcessOutputChunk(stream: .stdout, data: Data("hello\n".utf8)),
        ProcessOutputChunk(stream: .stderr, data: Data("warning\n".utf8))
    ]
    let runtime = TestRuntime(exitCode: 0, outputChunks: chunks)
    let manager = EngineContainerManager(runtime: runtime)
    let name = try ContainerName("logs")
    _ = try await manager.create(
        id: ContainerID("container-logs"),
        name: name,
        image: ImageReference("alpine"),
        command: ["sh"]
    )

    #expect(try await manager.outputSnapshot(for: .name(name)) == chunks)

    let stream = try await manager.outputStream(for: .id(ContainerID("container-logs")))
    var streamed: [ProcessOutputChunk] = []
    for await chunk in stream {
        streamed.append(chunk)
    }
    #expect(streamed == chunks)
}

@Test
func containerManagerRestoresAStoppedSpecificationAndPreparesItBeforeStart() async throws {
    let runtime = TestRuntime(exitCode: 0)
    let manager = EngineContainerManager(runtime: runtime)
    var record = try ContainerRecord(
        id: ContainerID("container-1"),
        name: ContainerName("hello"),
        image: ImageReference("alpine"),
        command: ["echo", "hello"],
        runtimeConfiguration: ContainerRuntimeConfiguration(
            networking: false,
            environment: ["MODE=test"],
            workingDirectory: "/work",
            user: "1000",
            hostname: "hello",
            mounts: [try ContainerMount(sourcePath: "/tmp", destinationPath: "/work")]
        ),
        state: .created
    )
    try record.markRunning()
    try record.markExited(code: 0)

    try await manager.restore(record)
    _ = try await manager.start(.id(record.id))

    #expect(await runtime.operations == [.prepare, .start])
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
    private let outputChunks: [ProcessOutputChunk]
    private(set) var operations: [Operation] = []

    init(
        exitCode: Int32,
        waitForever: Bool = false,
        outputChunks: [ProcessOutputChunk] = []
    ) {
        self.exitCode = exitCode
        self.waitForever = waitForever
        self.outputChunks = outputChunks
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

    func outputStream(for containerID: ContainerID) async throws -> AsyncStream<ProcessOutputChunk> {
        _ = containerID
        let chunks = outputChunks
        return AsyncStream { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            continuation.finish()
        }
    }

    func outputSnapshot(for containerID: ContainerID) async throws -> [ProcessOutputChunk] {
        _ = containerID
        return outputChunks
    }

    func writeStdin(_ data: Data, to containerID: ContainerID) async throws {
        _ = data
        _ = containerID
    }

    func closeStdin(for containerID: ContainerID) async throws {
        _ = containerID
    }

    func signal(_ signal: Int32, to containerID: ContainerID) async throws {
        _ = signal
        _ = containerID
    }
    func resize(_ size: RuntimeTerminalSize, for containerID: ContainerID) async throws { _ = size; _ = containerID }

    func prepareExec(_ specification: RuntimeExecSpecification) async throws {
        _ = specification
    }

    func startExec(_ id: ExecID) async throws { _ = id }
    func waitExec(_ id: ExecID) async throws -> ProcessOutput { _ = id; return ProcessOutput(exitCode: 0) }
    func execOutputStream(for id: ExecID) async throws -> AsyncStream<ProcessOutputChunk> {
        _ = id
        return AsyncStream { $0.finish() }
    }
    func writeExecStdin(_ data: Data, to id: ExecID) async throws { _ = data; _ = id }
    func closeExecStdin(for id: ExecID) async throws { _ = id }
    func resizeExec(_ id: ExecID, to size: RuntimeTerminalSize) async throws { _ = id; _ = size }

    func stop(_ containerID: ContainerID) async throws {
        _ = containerID
        operations.append(.stop)
    }

    func destroy(_ containerID: ContainerID) async throws {
        _ = containerID
        operations.append(.destroy)
    }
}
