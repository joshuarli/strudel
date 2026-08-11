import CryptoKit
import EngineModel
import Foundation

// MARK: - Native smolvm boundary

/// A machine configuration understood by an embedded smolvm implementation.
///
/// This is deliberately a Swift contract rather than a direct `libkrun` call.
/// `libkrun` configures and boots a guest, but it does not pull OCI images,
/// create the smolvm agent, or provide the agent's exec protocol. A native
/// adapter backed by smolvm's embedded Rust runtime must implement this
/// boundary. Keeping that adapter behind a typed protocol also makes the
/// lifecycle contract testable without a hypervisor.
public struct SmolVMNativeMachineSpecification: Sendable, Equatable {
    public let name: String
    public let image: String
    public let mounts: [SmolVMNativeMount]
    public let publishedPorts: [PublishedPort]
    public let cpus: Int
    public let memoryInBytes: UInt64
    public let networking: Bool

    public init(
        name: String,
        image: String,
        mounts: [SmolVMNativeMount],
        publishedPorts: [PublishedPort] = [],
        cpus: Int,
        memoryInBytes: UInt64,
        networking: Bool
    ) {
        self.name = name
        self.image = image
        self.mounts = mounts
        self.publishedPorts = publishedPorts
        self.cpus = cpus
        self.memoryInBytes = memoryInBytes
        self.networking = networking
    }
}

public struct SmolVMNativeMount: Sendable, Equatable {
    public let source: URL
    public let destination: String
    public let readOnly: Bool

    public init(source: URL, destination: String, readOnly: Bool) {
        self.source = source.standardizedFileURL
        self.destination = destination
        self.readOnly = readOnly
    }
}

/// The guest process requested from a prepared native machine.
public struct SmolVMNativeExecutionSpecification: Sendable, Equatable {
    public let command: [String]
    public let environment: [String]
    public let workingDirectory: String?
    public let terminal: Bool
    public let openStdin: Bool

    public init(
        command: [String],
        environment: [String],
        workingDirectory: String?,
        terminal: Bool,
        openStdin: Bool
    ) {
        self.command = command
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.terminal = terminal
        self.openStdin = openStdin
    }
}

public enum SmolVMNativeOutputEvent: Sendable, Equatable {
    case stdout(Data)
    case stderr(Data)
}

/// Errors returned by an embedded adapter are kept separate from process exit
/// status. A non-zero guest exit is a successful execution with that status;
/// inability to create, start, or communicate with the VM is an error.
public enum SmolVMNativeError: Error, Equatable, Sendable, LocalizedError {
    case unavailable
    case unsupported(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            "the smolvm native runtime is unavailable"
        case .unsupported(let capability):
            "smolvm native runtime does not support " + capability
        case .failed(let message):
            message
        }
    }
}

/// A prepared guest process. The native adapter is responsible for translating
/// this contract to smolvm's embedded agent protocol; it must not use the
/// `smolvm` executable as a hidden fallback.
public protocol SmolVMNativeExecution: Sendable {
    func start() async throws
    func wait() async throws -> Int32
    /// Return a replayable output stream. The adapter must retain output that
    /// arrives before this method is called; `start()` may race the stream
    /// consumer when a guest exits immediately.
    func output() async throws -> AsyncThrowingStream<SmolVMNativeOutputEvent, Error>
    func writeStdin(_ data: Data) async throws
    func closeStdin() async throws
    func signal(_ signal: Int32) async throws
    func resize(_ size: RuntimeTerminalSize) async throws
}

public extension SmolVMNativeExecution {
    func writeStdin(_ data: Data) async throws {
        _ = data
        throw SmolVMNativeError.unsupported("stdin")
    }

    func closeStdin() async throws {
        throw SmolVMNativeError.unsupported("stdin")
    }

    func signal(_ signal: Int32) async throws {
        _ = signal
        throw SmolVMNativeError.unsupported("signals")
    }

    func resize(_ size: RuntimeTerminalSize) async throws {
        _ = size
        throw SmolVMNativeError.unsupported("terminal resize")
    }
}

/// A running or reconnectable smolvm machine.
public protocol SmolVMNativeMachine: Sendable {
    func start() async throws
    /// Pull a registry source into this machine's own guest image store. Image
    /// stores are VM-local in smolvm, so pulling into Strudel's metadata
    /// catalog VM does not make the image executable in a workload VM.
    func pullImage(_ reference: String) async throws
    func prepareExecution(_ specification: SmolVMNativeExecutionSpecification) async throws -> any SmolVMNativeExecution
    func stop() async throws
    func delete() async throws
}

/// Native smolvm adapter implemented by a Rust/C bridge around the embedded
/// smolvm runtime. The bridge owns persistence and reconnect semantics; the
/// Swift runtime owns Docker container identity and lifecycle transitions.
public protocol SmolVMNativeBridge: Sendable {
    /// Return a persistent machine for this name, creating it when absent and
    /// reconnecting to it when smolvm already has a matching record.
    func openOrCreateMachine(_ specification: SmolVMNativeMachineSpecification) async throws -> any SmolVMNativeMachine
}

/// Explicit default for applications that have not linked a native adapter.
/// It is useful for dependency injection and, importantly, fails closed.
public struct UnavailableSmolVMNativeBridge: SmolVMNativeBridge {
    public init() {}

    public func openOrCreateMachine(_ specification: SmolVMNativeMachineSpecification) async throws -> any SmolVMNativeMachine {
        _ = specification
        throw SmolVMNativeError.unavailable
    }
}

// MARK: - Runtime

/// Docker's runtime boundary backed by the embedded smolvm API.
///
/// `SmolRuntime` requires a native bridge because smolvm's current public
/// implementation is Rust-only. This keeps the Swift process free of the
/// `smolvm` executable and makes the ABI boundary explicit until a C shim is
/// linked into the application. Machine names are deterministic, filesystem-
/// safe SHA-256 identifiers derived from `ContainerID`; the caller's ID is
/// never passed directly as a path or command fragment.
public actor SmolRuntime: Runtime {
    private let bridge: any SmolVMNativeBridge
    private var machines: [ContainerID: ManagedMachine] = [:]
    private var specifications: [ContainerID: RuntimeSpecification] = [:]
    private var executions: [ExecID: ManagedExecution] = [:]

    public init(bridge: any SmolVMNativeBridge) {
        self.bridge = bridge
    }

    /// Constructs a fail-closed runtime when no native bridge has been linked.
    /// Applications should pass their embedded smolvm adapter explicitly.
    public init() {
        self.bridge = UnavailableSmolVMNativeBridge()
    }

    public func publishesPortsNatively() async -> Bool { true }

    /// Stable smolvm machine key for a Docker container identity.
    public static func machineName(for containerID: ContainerID) -> String {
        let digest = SHA256.hash(data: Data(containerID.rawValue.utf8))
        let suffix = digest.prefix(24).map {
            let value = String($0, radix: 16)
            return value.count == 1 ? "0" + value : value
        }.joined()
        return "strudel-" + suffix
    }

    public func prepare(_ specification: RuntimeSpecification) async throws {
        let id = specification.containerID
        guard machines[id] == nil else {
            throw RuntimeError.duplicateContainer(id)
        }
        guard !specification.command.isEmpty else {
            throw SmolVMRuntimeError.emptyCommand
        }

        let nativeSpecification = try Self.nativeMachineSpecification(from: specification)
        let machine = try await bridge.openOrCreateMachine(nativeSpecification)
        machines[id] = ManagedMachine(machine: machine)
        specifications[id] = specification
    }

    public func start(_ containerID: ContainerID) async throws {
        guard var managed = machines[containerID], let specification = specifications[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        guard !managed.running else { return }

        let executionSpecification = try Self.nativeExecutionSpecification(from: specification)
        do {
            try await managed.machine.start()
            if let image = Self.registryImageToPull(for: specification) {
                _ = try await managed.machine.pullImage(image)
            }
            let execution = try await managed.machine.prepareExecution(executionSpecification)
            try await execution.start()
            var main = Self.managedExecution(execution, containerID: containerID)
            main.outputTask = Self.consumeOutput(execution, into: main.output)
            managed.main = main
            managed.running = true
            machines[containerID] = managed
        } catch {
            // A VM that booted but whose workload could not be prepared is not a
            // usable Docker container. Stop it, preserve the original failure,
            // and leave the prepared machine available for explicit destroy.
            try? await managed.machine.stop()
            throw error
        }
    }

    public func restart(_ containerID: ContainerID) async throws {
        guard let specification = specifications[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        try await stop(containerID)
        // `stop` intentionally preserves the machine record. Native smolvm
        // adapters reconnect this persistent name on the next start.
        _ = specification
        try await start(containerID)
    }

    public func stop(_ containerID: ContainerID) async throws {
        guard var managed = machines[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        try await managed.machine.stop()
        managed.running = false
        machines[containerID] = managed
    }

    public func wait(_ containerID: ContainerID) async throws -> ProcessOutput {
        guard let execution = machines[containerID]?.main else {
            throw RuntimeError.containerNotFound(containerID)
        }
        let result = try await Self.wait(for: execution)
        guard var managed = machines[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        try await managed.machine.stop()
        managed.running = false
        machines[containerID] = managed
        return result
    }

    public func outputSnapshot(for containerID: ContainerID) async throws -> [ProcessOutputChunk] {
        guard let execution = machines[containerID]?.main else {
            throw RuntimeError.containerNotFound(containerID)
        }
        return execution.output.snapshot()
    }

    public func outputStream(for containerID: ContainerID) async throws -> AsyncStream<ProcessOutputChunk> {
        guard let execution = machines[containerID]?.main else {
            throw RuntimeError.containerNotFound(containerID)
        }
        return execution.output.stream()
    }

    public func writeStdin(_ data: Data, to containerID: ContainerID) async throws {
        guard let machine = machines[containerID], machine.running, let execution = machine.main else {
            throw RuntimeError.containerNotFound(containerID)
        }
        try await execution.native.writeStdin(data)
    }

    public func closeStdin(for containerID: ContainerID) async throws {
        guard let machine = machines[containerID], machine.running, let execution = machine.main else {
            throw RuntimeError.containerNotFound(containerID)
        }
        try await execution.native.closeStdin()
    }

    public func signal(_ signal: Int32, to containerID: ContainerID) async throws {
        guard let machine = machines[containerID], machine.running, let execution = machine.main else {
            throw RuntimeError.containerNotFound(containerID)
        }
        try await execution.native.signal(signal)
    }

    public func resize(_ size: RuntimeTerminalSize, for containerID: ContainerID) async throws {
        guard let machine = machines[containerID], machine.running, let execution = machine.main else {
            throw RuntimeError.containerNotFound(containerID)
        }
        try await execution.native.resize(size)
    }

    public func prepareExec(_ specification: RuntimeExecSpecification) async throws {
        guard !specification.command.isEmpty else {
            throw SmolVMRuntimeError.emptyCommand
        }
        guard executions[specification.id] == nil else {
            throw RuntimeError.duplicateContainer(specification.containerID)
        }
        guard let machine = machines[specification.containerID], machine.running else {
            throw RuntimeError.containerNotFound(specification.containerID)
        }

        let nativeSpecification = SmolVMNativeExecutionSpecification(
            command: specification.command,
            environment: [],
            workingDirectory: "/",
            terminal: specification.io.terminal,
            openStdin: specification.io.openStdin
        )
        let execution = try await machine.machine.prepareExecution(nativeSpecification)
        executions[specification.id] = Self.managedExecution(
            execution,
            containerID: specification.containerID
        )
    }

    public func startExec(_ id: ExecID) async throws {
        guard var execution = executions[id] else {
            throw RuntimeError.containerNotFound(ContainerID(id.rawValue))
        }
        guard !execution.started else {
            return
        }
        try await execution.native.start()
        execution.started = true
        execution.outputTask = Self.consumeOutput(execution.native, into: execution.output)
        executions[id] = execution
    }

    public func waitExec(_ id: ExecID) async throws -> ProcessOutput {
        guard let execution = executions[id] else {
            throw RuntimeError.containerNotFound(ContainerID(id.rawValue))
        }
        guard execution.started else {
            throw SmolVMRuntimeError.executionNotStarted(id)
        }
        return try await Self.wait(for: execution)
    }

    public func execOutputStream(for id: ExecID) async throws -> AsyncStream<ProcessOutputChunk> {
        guard let execution = executions[id] else {
            throw RuntimeError.containerNotFound(ContainerID(id.rawValue))
        }
        return execution.output.stream()
    }

    public func writeExecStdin(_ data: Data, to id: ExecID) async throws {
        guard let execution = executions[id] else {
            throw RuntimeError.containerNotFound(ContainerID(id.rawValue))
        }
        try await execution.native.writeStdin(data)
    }

    public func closeExecStdin(for id: ExecID) async throws {
        guard let execution = executions[id] else {
            throw RuntimeError.containerNotFound(ContainerID(id.rawValue))
        }
        try await execution.native.closeStdin()
    }

    public func resizeExec(_ id: ExecID, to size: RuntimeTerminalSize) async throws {
        guard let execution = executions[id] else {
            throw RuntimeError.containerNotFound(ContainerID(id.rawValue))
        }
        try await execution.native.resize(size)
    }

    public func stop(_ containerID: ContainerID, destroying: Bool) async throws {
        if destroying {
            try await destroy(containerID)
        } else {
            try await stop(containerID)
        }
    }

    public func destroy(_ containerID: ContainerID) async throws {
        guard var managed = machines[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        if managed.running {
            try await managed.machine.stop()
            managed.running = false
        }
        try await managed.machine.delete()
        machines.removeValue(forKey: containerID)
        specifications.removeValue(forKey: containerID)
        executions = executions.filter { $0.value.containerID != containerID }
    }

    public func networkEndpoint(for containerID: ContainerID) async throws -> RuntimeNetworkEndpoint? {
        guard machines[containerID] != nil else {
            throw RuntimeError.containerNotFound(containerID)
        }
        throw SmolVMRuntimeError.unsupported("network endpoint discovery")
    }

    public func statistics(for containerID: ContainerID) async throws -> RuntimeStatistics {
        guard machines[containerID] != nil else {
            throw RuntimeError.containerNotFound(containerID)
        }
        throw SmolVMRuntimeError.unsupported("container statistics")
    }

    /// Runs one workload to completion and removes its persistent machine.
    public func run(_ specification: RuntimeSpecification) async throws -> ProcessOutput {
        try await prepare(specification)
        do {
            try await start(specification.containerID)
            let result = try await wait(specification.containerID)
            try await destroy(specification.containerID)
            return result
        } catch {
            try? await stop(specification.containerID)
            try? await destroy(specification.containerID)
            throw error
        }
    }

    // MARK: Mapping and process plumbing

    private static func nativeMachineSpecification(
        from specification: RuntimeSpecification
    ) throws -> SmolVMNativeMachineSpecification {
        try validateSupportedOptions(specification)
        if let nanoCPUs = specification.resources.nanoCPUs, nanoCPUs <= 0 {
            throw SmolVMRuntimeError.invalidResources("nanoCPUs must be positive")
        }
        let cpus = specification.resources.cpus
            ?? Self.cpus(fromNanoCPUs: specification.resources.nanoCPUs)
            ?? 4
        guard cpus > 0 else {
            throw SmolVMRuntimeError.invalidResources("cpus must be positive")
        }
        let memory = specification.resources.memoryInBytes ?? (8 * 1024 * 1024 * 1024)
        guard memory > 0 else {
            throw SmolVMRuntimeError.invalidResources("memory must be positive")
        }
        guard specification.publishedPorts.allSatisfy({
            $0.transport == .tcp && $0.hostPort != 0 && $0.containerPort != 0
        }) else {
            throw SmolVMRuntimeError.unsupported(
                "UDP, zero host ports, or zero container ports in published port mappings"
            )
        }
        return SmolVMNativeMachineSpecification(
            name: Self.machineName(for: specification.containerID),
            image: (specification.nativeImage ?? specification.image.canonicalDockerReference()).rawValue,
            mounts: specification.mounts.map {
                SmolVMNativeMount(source: $0.source, destination: $0.destination, readOnly: $0.readOnly)
            },
            publishedPorts: specification.publishedPorts,
            cpus: cpus,
            memoryInBytes: memory,
            networking: specification.networking
        )
    }

    /// Imported Docker archives are staged into a workload VM during boot and
    /// are represented by an absolute archive path (or smolvm's `local:`
    /// durable reference). Registry images must instead be copied into each
    /// workload VM's independent image store before `RunConfig` can execute
    /// them.
    private static func registryImageToPull(for specification: RuntimeSpecification) -> String? {
        let source = specification.nativeImage ?? specification.image.canonicalDockerReference()
        guard !source.rawValue.hasPrefix("/"), !source.rawValue.hasPrefix("local:") else {
            return nil
        }
        return source.rawValue
    }

    private static func nativeExecutionSpecification(
        from specification: RuntimeSpecification
    ) throws -> SmolVMNativeExecutionSpecification {
        try validateSupportedOptions(specification)
        guard specification.command.allSatisfy({ !$0.contains("\0") }) else {
            throw SmolVMRuntimeError.invalidCommand("command contains a NUL byte")
        }
        if let environment = specification.environment,
           !environment.allSatisfy({ !$0.contains("\0") }) {
            throw SmolVMRuntimeError.invalidCommand("environment contains a NUL byte")
        }
        if let workingDirectory = specification.workingDirectory,
           workingDirectory.contains("\0") {
            throw SmolVMRuntimeError.invalidCommand("working directory contains a NUL byte")
        }
        return SmolVMNativeExecutionSpecification(
            command: specification.command,
            environment: specification.environment ?? [],
            workingDirectory: specification.workingDirectory,
            terminal: specification.io.terminal,
            openStdin: specification.io.openStdin
        )
    }

    private static func validateSupportedOptions(_ specification: RuntimeSpecification) throws {
        if !specification.hostEntries.isEmpty {
            throw SmolVMRuntimeError.unsupported("custom host entries")
        }
        if specification.user != nil {
            throw SmolVMRuntimeError.unsupported("user selection")
        }
        if specification.hostname != nil {
            throw SmolVMRuntimeError.unsupported("hostname selection")
        }
        if specification.rootfsReadOnly {
            throw SmolVMRuntimeError.unsupported("read-only root filesystems")
        }
        if specification.shmSizeInBytes != nil {
            throw SmolVMRuntimeError.unsupported("custom shared memory")
        }
        if !specification.sysctls.isEmpty {
            throw SmolVMRuntimeError.unsupported("sysctls")
        }
        if !specification.capAdd.isEmpty || !specification.capDrop.isEmpty {
            throw SmolVMRuntimeError.unsupported("Linux capabilities")
        }
        if specification.noNewPrivileges {
            throw SmolVMRuntimeError.unsupported("no-new-privileges")
        }
        if specification.initProcess {
            throw SmolVMRuntimeError.unsupported("init processes")
        }
        if !specification.dnsServers.isEmpty || !specification.dnsSearchDomains.isEmpty || !specification.dnsOptions.isEmpty {
            throw SmolVMRuntimeError.unsupported("custom DNS")
        }
        if specification.mounts.contains(where: { $0.kind == .tmpfs }) {
            throw SmolVMRuntimeError.unsupported("tmpfs mounts")
        }
    }

    private static func cpus(fromNanoCPUs value: Int64?) -> Int? {
        guard let value, value > 0 else { return nil }
        let billion: Int64 = 1_000_000_000
        return Int((value + billion - 1) / billion)
    }

    private static func managedExecution(
        _ native: any SmolVMNativeExecution,
        containerID: ContainerID
    ) -> ManagedExecution {
        ManagedExecution(native: native, output: SmolVMOutputRelay(), containerID: containerID)
    }

    private static func consumeOutput(
        _ execution: any SmolVMNativeExecution,
        into relay: SmolVMOutputRelay
    ) -> Task<Void, Never> {
        Task {
            do {
                let stream = try await execution.output()
                for try await event in stream {
                    switch event {
                    case .stdout(let data):
                        relay.append(ProcessOutputChunk(stream: .stdout, data: data))
                    case .stderr(let data):
                        relay.append(ProcessOutputChunk(stream: .stderr, data: data))
                    }
                }
                relay.finish()
            } catch {
                relay.fail(error)
            }
        }
    }

    private static func wait(for execution: ManagedExecution) async throws -> ProcessOutput {
        let exitCode = try await execution.native.wait()
        if let task = execution.outputTask {
            await task.value
        }
        if let error = execution.output.failureError() {
            throw error
        }
        return execution.output.result(exitCode: exitCode)
    }

}

private struct ManagedMachine: Sendable {
    let machine: any SmolVMNativeMachine
    var running = false
    var main: ManagedExecution?
}

private struct ManagedExecution: Sendable {
    let native: any SmolVMNativeExecution
    let output: SmolVMOutputRelay
    let containerID: ContainerID?
    var started = false
    var outputTask: Task<Void, Never>?
}

public enum SmolVMRuntimeError: Error, Equatable, Sendable, LocalizedError {
    case emptyCommand
    case invalidCommand(String)
    case stdinUnavailable(ContainerID)
    case invalidResources(String)
    case executionNotStarted(ExecID)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .emptyCommand:
            "a smolvm workload command cannot be empty"
        case .invalidCommand(let reason):
            "invalid smolvm command: " + reason
        case .stdinUnavailable(let id):
            "stdin is unavailable for container \(id)"
        case .invalidResources(let reason):
            "invalid smolvm resources: \(reason)"
        case .executionNotStarted(let id):
            "exec \(id) has not been started"
        case .unsupported(let capability):
            "smolvm runtime does not support \(capability)"
        }
    }
}

private final class SmolVMOutputRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()
    private var chunks: [ProcessOutputChunk] = []
    private var continuations: [UUID: AsyncStream<ProcessOutputChunk>.Continuation] = [:]
    private var finished = false
    private var failure: Error?

    func append(_ chunk: ProcessOutputChunk) {
        let subscribers = lock.withLock { () -> [AsyncStream<ProcessOutputChunk>.Continuation] in
            switch chunk.stream {
            case .stdout: stdout.append(chunk.data)
            case .stderr: stderr.append(chunk.data)
            }
            chunks.append(chunk)
            return Array(continuations.values)
        }
        for subscriber in subscribers { subscriber.yield(chunk) }
    }

    func stream() -> AsyncStream<ProcessOutputChunk> {
        let identifier = UUID()
        return AsyncStream { continuation in
            let alreadyFinished = lock.withLock { () -> Bool in
                for chunk in chunks { continuation.yield(chunk) }
                if !finished { continuations[identifier] = continuation }
                return finished
            }
            if alreadyFinished { continuation.finish() }
            continuation.onTermination = { [weak self] _ in
                _ = self?.lock.withLock { self?.continuations.removeValue(forKey: identifier) }
            }
        }
    }

    func finish() {
        let subscribers = lock.withLock { () -> [AsyncStream<ProcessOutputChunk>.Continuation] in
            finished = true
            defer { continuations.removeAll() }
            return Array(continuations.values)
        }
        for subscriber in subscribers { subscriber.finish() }
    }

    func fail(_ error: Error) {
        lock.withLock { failure = error }
        finish()
    }

    func snapshot() -> [ProcessOutputChunk] { lock.withLock { chunks } }

    func failureError() -> Error? { lock.withLock { failure } }

    func result(exitCode: Int32) -> ProcessOutput {
        lock.withLock {
            ProcessOutput(stdout: stdout, stderr: stderr, exitCode: exitCode)
        }
    }
}
