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

@Test
func containerManagerPersistsAndPreparesRequestedResourcesAndIsolation() async throws {
    let runtime = TestRuntime(exitCode: 0)
    let manager = EngineContainerManager(runtime: runtime)
    let resources = ContainerResourceConfiguration(memoryInBytes: 536_870_912, cpus: 2)
    let publishedPorts = [PublishedPort(hostPort: 8080, containerPort: 80)]
    let nativeImage = ImageReference("/private/strudel/images/build-output.tar")

    let record = try await manager.create(
        id: ContainerID("container-resources"),
        name: ContainerName("resources"),
        image: ImageReference("alpine"),
        command: ["sleep", "30"],
        publishedPorts: publishedPorts,
        nativeImage: nativeImage,
        mounts: [RuntimeMount.tmpfs(destination: "/run", options: ["size=8m"])],
        resources: resources,
        rootfsReadOnly: true,
        shmSizeInBytes: 134_217_728,
        sysctls: ["net.ipv4.ip_forward": "1"],
        capAdd: ["NET_ADMIN"],
        capDrop: ["MKNOD"],
        noNewPrivileges: true,
        initProcess: true,
        dnsServers: ["1.1.1.1"]
    )

    #expect(record.runtimeConfiguration.resources == resources)
    #expect(record.runtimeConfiguration.publishedPorts == publishedPorts)
    #expect(record.runtimeConfiguration.nativeImage == nativeImage)
    #expect(record.runtimeConfiguration.rootfsReadOnly)
    #expect(record.runtimeConfiguration.mounts.first?.kind == .tmpfs)
    let specification = try #require(await runtime.preparedSpecifications.last)
    #expect(specification.resources == resources)
    #expect(specification.publishedPorts == publishedPorts)
    #expect(specification.nativeImage == nativeImage)
    #expect(specification.rootfsReadOnly)
    #expect(specification.shmSizeInBytes == 134_217_728)
    #expect(specification.sysctls["net.ipv4.ip_forward"] == "1")
    #expect(specification.capAdd == ["NET_ADMIN"])
    #expect(specification.noNewPrivileges)
    #expect(specification.initProcess)
    #expect(specification.dnsServers == ["1.1.1.1"])
}

@Test
func containerManagerUpdatesOnlyTheEngineOwnedRestartPolicy() async throws {
    let runtime = TestRuntime(exitCode: 0)
    let manager = EngineContainerManager(runtime: runtime)
    let resources = ContainerResourceConfiguration(memoryInBytes: 536_870_912, cpus: 2)
    let id = ContainerID("container-policy")
    _ = try await manager.create(
        id: id,
        name: ContainerName("policy"),
        image: ImageReference("alpine"),
        command: ["sleep", "30"],
        resources: resources
    )

    let updated = try await manager.updateRestartPolicy(
        ContainerRestartPolicy(name: .onFailure, maximumRetryCount: 3),
        for: .id(id)
    )

    #expect(updated.runtimeConfiguration.restartPolicy.name == .onFailure)
    #expect(updated.runtimeConfiguration.restartPolicy.maximumRetryCount == 3)
    #expect(updated.runtimeConfiguration.resources == resources)
    #expect((try await manager.inspect(.id(id))).runtimeConfiguration.restartPolicy.name == .onFailure)
}

@Test
func containerManagerHonorsOnFailureRetryLimitAndReportsRestarting() async throws {
    let runtime = TestRuntime(exitCode: 1, supportsRestart: true)
    let manager = EngineContainerManager(runtime: runtime)
    let id = ContainerID("container-restart")
    _ = try await manager.create(
        id: id,
        name: ContainerName("restart"),
        image: ImageReference("alpine"),
        command: ["false"],
        restartPolicy: ContainerRestartPolicy(name: .onFailure, maximumRetryCount: 1)
    )
    _ = try await manager.start(.id(id))

    try await Task.sleep(nanoseconds: 150_000_000)
    let restarted = try await eventually {
        await runtime.operations.contains(.restart)
    }
    #expect(restarted)
    let stopped = try await eventually {
        try await manager.inspect(.id(id)).state == .exited
    }
    #expect(stopped)
    #expect(try await manager.inspect(.id(id)).exitCode == 1)
}

private func eventually(
    attempts: Int = 50,
    _ condition: @escaping @Sendable () async throws -> Bool
) async throws -> Bool {
    for _ in 0..<attempts {
        if try await condition() {
            return true
        }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return false
}

private actor TestRuntime: Runtime {
    enum Operation: Equatable, Sendable {
        case prepare
        case start
        case restart
        case wait
        case stop
        case destroy
    }

    private let exitCode: Int32
    private let waitForever: Bool
    private let outputChunks: [ProcessOutputChunk]
    private let supportsRestart: Bool
    private(set) var operations: [Operation] = []
    private(set) var preparedSpecifications: [RuntimeSpecification] = []

    init(
        exitCode: Int32,
        waitForever: Bool = false,
        outputChunks: [ProcessOutputChunk] = [],
        supportsRestart: Bool = false
    ) {
        self.exitCode = exitCode
        self.waitForever = waitForever
        self.outputChunks = outputChunks
        self.supportsRestart = supportsRestart
    }

    func prepare(_ specification: RuntimeSpecification) async throws {
        preparedSpecifications.append(specification)
        operations.append(.prepare)
    }

    func start(_ containerID: ContainerID) async throws {
        _ = containerID
        operations.append(.start)
    }

    func restart(_ containerID: ContainerID) async throws {
        _ = containerID
        guard supportsRestart else { throw RuntimeError.notImplemented }
        operations.append(.restart)
    }

    func wait(_ containerID: ContainerID) async throws -> ProcessOutput {
        _ = containerID
        operations.append(.wait)
        while waitForever {
            try await Task.sleep(nanoseconds: 10_000_000)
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
