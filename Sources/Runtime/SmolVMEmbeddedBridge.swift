import EngineModel
import Foundation
import SmolVMSDK

/// Concrete native bridge from Strudel's runtime contract to the Swift 6.3
/// smolvm SDK. This adapter calls the SDK's versioned C ABI library directly;
/// it never starts the `smolvm` executable or connects to a smolvm daemon.
public struct SmolVMEmbeddedBridge: SmolVMNativeBridge, Sendable {
    private let runtime: SmolVMRuntime

    public init(configuration: SmolVMRuntimeConfiguration) throws {
        runtime = try SmolVMRuntime(configuration: configuration)
    }

    /// Shares one already-configured SDK runtime with image and build services.
    /// smolvm's asset and state paths are process-wide, so the daemon creates
    /// this object once and hands the same owner to every native adapter.
    public init(runtime: SmolVMRuntime) {
        self.runtime = runtime
    }

    public func openOrCreateMachine(
        _ specification: SmolVMNativeMachineSpecification
    ) async throws -> any SmolVMNativeMachine {
        let nativeSpecification = try Self.machineSpecification(from: specification)
        let runtime = runtime
        return try await Task.detached {
            let machine = try runtime.openOrCreateMachine(nativeSpecification)
            return SmolVMEmbeddedMachine(machine: machine)
        }.value
    }

    private static func machineSpecification(
        from specification: SmolVMNativeMachineSpecification
    ) throws -> SmolVMMachineSpecification {
        guard let cpus = UInt8(exactly: specification.cpus) else {
            throw SmolVMNativeError.failed("smolvm supports at most \(UInt8.max) virtual CPUs")
        }
        let bytesPerMiB: UInt64 = 1024 * 1024
        let memoryMiB = (specification.memoryInBytes + bytesPerMiB - 1) / bytesPerMiB
        guard let memory = UInt32(exactly: memoryMiB), memory > 0 else {
            throw SmolVMNativeError.failed("smolvm memory must fit a positive UInt32 MiB value")
        }
        return SmolVMMachineSpecification(
            name: specification.name,
            image: specification.image,
            mounts: specification.mounts.map {
                SmolVMHostMount(source: $0.source, target: $0.destination, readOnly: $0.readOnly)
            },
            ports: specification.publishedPorts.map {
                SmolVMPortMapping(host: $0.hostPort, guest: $0.containerPort)
            },
            resources: SmolVMResources(cpus: cpus, memoryMiB: memory, network: specification.networking)
        )
    }
}

private final class SmolVMEmbeddedMachine: SmolVMNativeMachine, @unchecked Sendable {
    private let machine: SmolVMMachine

    init(machine: SmolVMMachine) {
        self.machine = machine
    }

    func start() async throws {
        let machine = machine
        try await Task.detached { try machine.start() }.value
    }

    func pullImage(_ reference: String) async throws {
        let machine = machine
        _ = try await Task.detached { try machine.pullImage(reference) }.value
    }

    func prepareExecution(
        _ specification: SmolVMNativeExecutionSpecification
    ) async throws -> any SmolVMNativeExecution {
        guard !specification.terminal, !specification.openStdin else {
            throw SmolVMNativeError.unsupported("interactive terminal and stdin")
        }
        let environment = try specification.environment.map(Self.environmentEntry)
        let execution = machine.prepareExecution(
            SmolVMExecutionSpecification(
                command: specification.command,
                environment: environment,
                workingDirectory: specification.workingDirectory
            )
        )
        return SmolVMEmbeddedExecution(execution: execution)
    }

    func stop() async throws {
        let machine = machine
        try await Task.detached { try machine.stop() }.value
    }

    func delete() async throws {
        let machine = machine
        try await Task.detached { try machine.delete() }.value
    }

    private static func environmentEntry(_ entry: String) throws -> SmolVMEnvironmentEntry {
        guard let separator = entry.firstIndex(of: "="), separator != entry.startIndex else {
            throw SmolVMNativeError.failed("environment entries must use KEY=VALUE form")
        }
        return SmolVMEnvironmentEntry(
            key: String(entry[..<separator]),
            value: String(entry[entry.index(after: separator)...])
        )
    }
}

private final class SmolVMEmbeddedExecution: SmolVMNativeExecution, @unchecked Sendable {
    private let execution: SmolVMExecution

    init(execution: SmolVMExecution) {
        self.execution = execution
    }

    func start() async throws {
        let execution = execution
        try await Task.detached { try execution.start() }.value
    }

    func wait() async throws -> Int32 {
        try await execution.wait()
    }

    func output() async throws -> AsyncThrowingStream<SmolVMNativeOutputEvent, Error> {
        let source = try execution.output()
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    for try await event in source {
                        switch event {
                        case .stdout(let data): continuation.yield(.stdout(data))
                        case .stderr(let data): continuation.yield(.stderr(data))
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}
