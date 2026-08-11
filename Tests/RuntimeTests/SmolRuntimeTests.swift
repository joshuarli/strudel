import EngineModel
import Foundation
import Runtime
import Testing

@Test
func smolRuntimeStartsTheMainOutputRelayBeforeWaiting() async throws {
    let execution = NativeExecutionStub(
        events: [
            .stdout(Data("hello\n".utf8)),
            .stderr(Data("warning\n".utf8)),
        ],
        exitCode: 7
    )
    let runtime = SmolRuntime(bridge: NativeBridgeStub(execution: execution))
    let id = ContainerID("smol-runtime-output")
    try await runtime.prepare(
        RuntimeSpecification(
            containerID: id,
            image: ImageReference("alpine"),
            command: ["echo", "hello"]
        )
    )

    try await runtime.start(id)
    let result = try await runtime.wait(id)

    #expect(result.exitCode == 7)
    #expect(result.stdout == Data("hello\n".utf8))
    #expect(result.stderr == Data("warning\n".utf8))
    #expect(try await runtime.outputSnapshot(for: id).count == 2)
}

@Test
func smolRuntimeMapsComposeTCPPortsToTheNativeMachine() async throws {
    let execution = NativeExecutionStub(events: [], exitCode: 0)
    let bridge = RecordingNativeBridge(execution: execution)
    let runtime = SmolRuntime(bridge: bridge)
    let id = ContainerID("smol-runtime-port-map")
    let ports = [PublishedPort(hostPort: 8080, containerPort: 80)]

    try await runtime.prepare(
        RuntimeSpecification(
            containerID: id,
            image: ImageReference("nginx"),
            command: ["nginx", "-g", "daemon off;"],
            publishedPorts: ports
        )
    )

    let specification = try #require(await bridge.lastSpecification)
    #expect(specification.publishedPorts == ports)
    #expect(await runtime.publishesPortsNatively())
}

@Test
func smolRuntimePullsRegistryImagesIntoEachWorkloadVM() async throws {
    let execution = NativeExecutionStub(events: [], exitCode: 0)
    let bridge = NativeBridgeStub(execution: execution)
    let runtime = SmolRuntime(bridge: bridge)
    let id = ContainerID("smol-runtime-registry-pull")

    try await runtime.prepare(
        RuntimeSpecification(
            containerID: id,
            image: ImageReference("alpine"),
            command: ["echo", "hello"]
        )
    )
    try await runtime.start(id)
    _ = try await runtime.wait(id)

    #expect(bridge.machine.pulledImages == ["docker.io/library/alpine:latest"])
}

private final class NativeBridgeStub: SmolVMNativeBridge, @unchecked Sendable {
    let machine: NativeMachineStub

    init(execution: NativeExecutionStub) {
        machine = NativeMachineStub(execution: execution)
    }

    func openOrCreateMachine(
        _ specification: SmolVMNativeMachineSpecification
    ) async throws -> any SmolVMNativeMachine {
        _ = specification
        return machine
    }
}

private actor RecordingNativeBridge: SmolVMNativeBridge {
    private let machine: NativeMachineStub
    private(set) var lastSpecification: SmolVMNativeMachineSpecification?

    init(execution: NativeExecutionStub) {
        machine = NativeMachineStub(execution: execution)
    }

    func openOrCreateMachine(
        _ specification: SmolVMNativeMachineSpecification
    ) async throws -> any SmolVMNativeMachine {
        lastSpecification = specification
        return machine
    }
}

private final class NativeMachineStub: SmolVMNativeMachine, @unchecked Sendable {
    private let execution: NativeExecutionStub
    private(set) var pulledImages: [String] = []

    init(execution: NativeExecutionStub) {
        self.execution = execution
    }

    func start() async throws {}

    func pullImage(_ reference: String) async throws {
        pulledImages.append(reference)
    }

    func prepareExecution(
        _ specification: SmolVMNativeExecutionSpecification
    ) async throws -> any SmolVMNativeExecution {
        _ = specification
        return execution
    }

    func stop() async throws {}
    func delete() async throws {}
}

private final class NativeExecutionStub: SmolVMNativeExecution, @unchecked Sendable {
    private let events: [SmolVMNativeOutputEvent]
    private let exitCode: Int32

    init(events: [SmolVMNativeOutputEvent], exitCode: Int32) {
        self.events = events
        self.exitCode = exitCode
    }

    func start() async throws {}
    func wait() async throws -> Int32 { exitCode }

    func output() async throws -> AsyncThrowingStream<SmolVMNativeOutputEvent, Error> {
        let events = events
        return AsyncThrowingStream { continuation in
            for event in events {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }
}
