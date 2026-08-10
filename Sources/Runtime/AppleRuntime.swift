import Containerization
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import EngineModel
import Foundation

/// The direct Apple Containerization runtime used by the M0 lifecycle spike.
///
/// `AppleRuntime` deliberately owns `ContainerManager` rather than shelling out
/// to Apple's `container` command. The manager owns the OCI image store and the
/// VM resources for every prepared container, while this actor owns their
/// Engine-facing identities and captured process output.
public actor AppleRuntime: Runtime {
    private var manager: ContainerManager
    private var containers: [ContainerID: LinuxContainer] = [:]
    private var outputCaptures: [ContainerID: ProcessOutputCapture] = [:]
    private var inputRelays: [ContainerID: ProcessInputRelay] = [:]
    private var preparing: Set<ContainerID> = []
    private var running: Set<ContainerID> = []
    private var execs: [ExecID: PreparedExec] = [:]
    private var networkEndpoints: [ContainerID: RuntimeNetworkEndpoint] = [:]
    private var specifications: [ContainerID: RuntimeSpecification] = [:]

    /// Creates a runtime backed directly by Containerization's VM APIs.
    ///
    /// The kernel is deliberately an explicit input: Containerization requires
    /// a caller-supplied ARM Linux kernel and different workloads may need
    /// different kernel configurations. The image store at `stateRoot` persists
    /// pulled OCI image content; individual runtime directories are removed by
    /// `destroy(_:)`.
    public init(
        kernelURL: URL,
        stateRoot: URL,
        initfsReference: String = "ghcr.io/apple/containerization/vminit:0.30.0"
    ) async throws {
        guard FileManager.default.fileExists(atPath: kernelURL.path) else {
            throw AppleRuntimeError.kernelNotFound(kernelURL)
        }

        manager = try await ContainerManager(
            kernel: Kernel(path: kernelURL, platform: .linuxArm),
            initfsReference: initfsReference,
            root: stateRoot,
            // VZNATNetworkDeviceAttachment is provided by
            // Virtualization.framework and does not require the restricted
            // com.apple.vm.networking entitlement required by VmnetNetwork.
            network: EntitlementFreeNATNetwork()
        )

        // DO NOT REMOVE: this is the deferred native-vmnet backend. It needs
        // an Apple-authorized com.apple.vm.networking profile before it can be
        // enabled on this Mac.
        // manager = try await ContainerManager(
        //     kernel: Kernel(path: kernelURL, platform: .linuxArm),
        //     initfsReference: initfsReference,
        //     root: stateRoot,
        //     network: try VmnetNetwork()
        // )
    }

    public func prepare(_ specification: RuntimeSpecification) async throws {
        guard containers[specification.containerID] == nil,
              !preparing.contains(specification.containerID) else {
            throw RuntimeError.duplicateContainer(specification.containerID)
        }
        guard !specification.command.isEmpty else {
            throw AppleRuntimeError.emptyCommand
        }

        let outputCapture = ProcessOutputCapture()
        let inputRelay = specification.io.openStdin ? ProcessInputRelay() : nil
        preparing.insert(specification.containerID)
        defer { preparing.remove(specification.containerID) }

        // `ContainerManager.create` is mutating and async. Swift intentionally
        // forbids passing an actor-isolated stored value `inout` across that
        // suspension point, so use its value semantics explicitly. M0 passes
        // network allocation state before the updated manager is stored back.
        var manager = manager
        let imageReference = specification.image.canonicalDockerReference()
        let image = try await manager.imageStore.get(reference: imageReference.rawValue)
        let runtimeDirectory = manager.imageStore.path
            .appendingPathComponent("containers", isDirectory: true)
            .appendingPathComponent(specification.containerID.rawValue, isDirectory: true)
        let container: LinuxContainer
        do {
            container = try await manager.create(
                specification.containerID.rawValue,
                image: image,
                rootfsSizeInBytes: 1_073_741_824,
                readOnly: specification.rootfsReadOnly,
                networking: specification.networking
            ) { config in
                if let cpus = specification.resources.cpus {
                    config.cpus = cpus
                }
                if let memoryInBytes = specification.resources.memoryInBytes {
                    config.memoryInBytes = memoryInBytes
                }
                if let shmSizeInBytes = specification.shmSizeInBytes {
                    config.mounts.removeAll { $0.destination == "/dev/shm" }
                    let sizeInKiB = max(1, (shmSizeInBytes + 1023) / 1024)
                    config.mounts.append(
                        .any(
                            type: "tmpfs",
                            source: "tmpfs",
                            destination: "/dev/shm",
                            options: ["nosuid", "noexec", "nodev", "mode=1777", "size=\(sizeInKiB)k"]
                        )
                    )
                }
                config.process.arguments = specification.command
                config.process.noNewPrivileges = specification.noNewPrivileges
                config.process.capabilities = try Self.capabilities(
                    adding: specification.capAdd,
                    dropping: specification.capDrop
                )
                config.useInit = specification.initProcess
                config.sysctl = specification.sysctls
                if !specification.dnsServers.isEmpty ||
                    !specification.dnsSearchDomains.isEmpty ||
                    !specification.dnsOptions.isEmpty
                {
                    config.dns = DNS(
                        nameservers: specification.dnsServers.isEmpty ? DNS.defaultNameservers : specification.dnsServers,
                        searchDomains: specification.dnsSearchDomains,
                        options: specification.dnsOptions
                    )
                }
                if let workingDirectory = specification.workingDirectory {
                    config.process.workingDirectory = workingDirectory
                }
                if let environment = specification.environment {
                    config.process.environmentVariables = Self.mergedEnvironment(
                        base: config.process.environmentVariables,
                        overrides: environment
                    )
                }
                if let user = specification.user {
                    if let numericUser = UInt32(user) {
                        config.process.user.uid = numericUser
                        config.process.user.gid = numericUser
                    } else {
                        config.process.user.username = user
                    }
                }
                config.process.terminal = specification.io.terminal
                config.process.stdin = inputRelay
                config.process.stdout = outputCapture.stdout
                config.process.stderr = specification.io.terminal ? nil : outputCapture.stderr
                if let hostname = specification.hostname {
                    config.hostname = hostname
                }
                for mount in specification.mounts {
                    switch mount.kind {
                    case .host:
                        config.mounts.append(
                            Mount.share(
                                source: mount.source.path,
                                destination: mount.destination,
                                options: mount.readOnly ? ["ro"] : []
                            )
                        )
                    case .tmpfs:
                        var options = mount.options
                        if mount.readOnly && !options.contains("ro") {
                            options.append("ro")
                        }
                        config.mounts.append(
                            Mount.any(
                                type: "tmpfs",
                                source: "tmpfs",
                                destination: mount.destination,
                                options: options
                            )
                        )
                    }
                }
                if !specification.hostEntries.isEmpty {
                    var hosts = Hosts.default
                    hosts.entries.append(contentsOf: specification.hostEntries.map {
                        Hosts.Entry(ipAddress: $0.address.description, hostnames: $0.hostnames)
                    })
                    config.hosts = hosts
                }
            }
        } catch {
            // `ContainerManager.create` allocates this directory before it
            // unpacks the image. Undo that allocation when later preparation
            // fails, while preserving failures that mean cleanup was not done.
            if FileManager.default.fileExists(atPath: runtimeDirectory.path) {
                try manager.delete(specification.containerID.rawValue)
            }
            throw error
        }

        self.manager = manager
        containers[specification.containerID] = container
        specifications[specification.containerID] = specification
        outputCaptures[specification.containerID] = outputCapture
        inputRelays[specification.containerID] = inputRelay
        if let interface = container.interfaces.first {
            networkEndpoints[specification.containerID] = RuntimeNetworkEndpoint(
                address: EngineModel.IPv4Address(value: interface.ipv4Address.address.value),
                prefixLength: interface.ipv4Address.prefix.length
            )
        }
    }

    private static func mergedEnvironment(base: [String], overrides: [String]) -> [String] {
        var values = base
        for override in overrides {
            let key = override.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init)
            guard let key, !key.isEmpty else { continue }
            values.removeAll { existing in
                existing.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) == key
            }
            values.append(override)
        }
        return values
    }

    private static func capabilities(
        adding additions: [String],
        dropping drops: [String]
    ) throws -> Containerization.LinuxCapabilities {
        let normalizedAdditions: [CapabilityName?]
        do {
            normalizedAdditions = try additions.map { rawValue -> CapabilityName? in
                if rawValue.uppercased() == "ALL" { return nil }
                return try CapabilityName(rawValue: rawValue)
            }
        } catch {
            throw AppleRuntimeError.invalidCapability(additions.joined(separator: ","))
        }
        let normalizedDrops: [CapabilityName?]
        do {
            normalizedDrops = try drops.map { rawValue -> CapabilityName? in
                if rawValue.uppercased() == "ALL" { return nil }
                return try CapabilityName(rawValue: rawValue)
            }
        } catch {
            throw AppleRuntimeError.invalidCapability(drops.joined(separator: ","))
        }
        var capabilities = additions.contains(where: { $0.uppercased() == "ALL" })
            ? Containerization.LinuxCapabilities.allCapabilities
            : Containerization.LinuxCapabilities.defaultOCICapabilities
        let added = normalizedAdditions.compactMap { $0 }
        let dropped = normalizedDrops.compactMap { $0 }
        for capability in added {
            capabilities.bounding.append(capability)
            capabilities.effective.append(capability)
            capabilities.permitted.append(capability)
        }
        if drops.contains(where: { $0.uppercased() == "ALL" }) {
            capabilities = Containerization.LinuxCapabilities()
        } else {
            capabilities.bounding.removeAll { dropped.contains($0) }
            capabilities.effective.removeAll { dropped.contains($0) }
            capabilities.inheritable.removeAll { dropped.contains($0) }
            capabilities.permitted.removeAll { dropped.contains($0) }
            capabilities.ambient.removeAll { dropped.contains($0) }
        }
        return capabilities
    }

    /// Pulls exactly the native ARM64 platform into the shared OCI store.
    /// Container preparation intentionally never calls this fallback path.
    @discardableResult
    public func pull(_ reference: ImageReference) async throws -> ImageRecord {
        let image = try await manager.imageStore.pull(reference: reference.rawValue, platform: .current)
        return ImageRecord(reference: ImageReference(image.reference), digest: image.digest, architecture: .arm64)
    }

    /// Vends the one image store shared by Engine image operations and runtime
    /// preparation. `Containerization.ImageStore` is itself an actor.
    public func imageStore() -> Containerization.ImageStore {
        manager.imageStore
    }

    public func start(_ containerID: ContainerID) async throws {
        guard let container = containers[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        try await container.create()
        try await container.start()
        running.insert(containerID)
    }

    public func restart(_ containerID: ContainerID) async throws {
        guard let specification = specifications[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        try await destroy(containerID)
        try await prepare(specification)
        try await start(containerID)
    }

    public func stop(_ containerID: ContainerID) async throws {
        guard let container = containers[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        guard running.contains(containerID) else {
            return
        }
        try await container.stop()
        running.remove(containerID)
    }

    public func wait(_ containerID: ContainerID) async throws -> ProcessOutput {
        guard let container = containers[containerID],
              let outputCapture = outputCaptures[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        let exitStatus = try await container.wait()
        try await stop(containerID)
        return outputCapture.output(exitCode: exitStatus.exitCode)
    }

    public func outputStream(for containerID: ContainerID) throws -> AsyncStream<ProcessOutputChunk> {
        guard let outputCapture = outputCaptures[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        return outputCapture.stream()
    }

    public func outputSnapshot(for containerID: ContainerID) throws -> [ProcessOutputChunk] {
        guard let outputCapture = outputCaptures[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        return outputCapture.snapshot()
    }

    public func writeStdin(_ data: Data, to containerID: ContainerID) throws {
        guard let inputRelay = inputRelays[containerID] else {
            throw AppleRuntimeError.stdinUnavailable(containerID)
        }
        inputRelay.write(data)
    }

    public func closeStdin(for containerID: ContainerID) throws {
        guard let inputRelay = inputRelays[containerID] else {
            throw AppleRuntimeError.stdinUnavailable(containerID)
        }
        inputRelay.finish()
    }

    public func signal(_ signal: Int32, to containerID: ContainerID) async throws {
        guard let container = containers[containerID], running.contains(containerID) else {
            throw RuntimeError.containerNotFound(containerID)
        }
        try await container.kill(Signal(rawValue: signal))
    }

    public func resize(_ size: RuntimeTerminalSize, for containerID: ContainerID) async throws {
        guard let container = containers[containerID] else { throw RuntimeError.containerNotFound(containerID) }
        try await container.resize(to: Terminal.Size(width: size.columns, height: size.rows))
    }

    public func prepareExec(_ specification: RuntimeExecSpecification) async throws {
        guard !specification.command.isEmpty else {
            throw AppleRuntimeError.emptyCommand
        }
        guard execs[specification.id] == nil else {
            throw RuntimeError.duplicateContainer(specification.containerID)
        }
        guard let container = containers[specification.containerID], running.contains(specification.containerID) else {
            throw RuntimeError.containerNotFound(specification.containerID)
        }
        let output = ProcessOutputCapture()
        let input = specification.io.openStdin ? ProcessInputRelay() : nil
        let process = try await container.exec(specification.id.rawValue) { config in
            config.arguments = specification.command
            config.workingDirectory = "/"
            config.terminal = specification.io.terminal
            config.stdin = input
            config.stdout = output.stdout
            config.stderr = specification.io.terminal ? nil : output.stderr
        }
        execs[specification.id] = PreparedExec(
            containerID: specification.containerID,
            process: process,
            output: output,
            input: input
        )
    }

    public func startExec(_ id: ExecID) async throws {
        guard let exec = execs[id] else {
            throw RuntimeError.containerNotFound(ContainerID(id.rawValue))
        }
        try await exec.process.start()
    }

    public func waitExec(_ id: ExecID) async throws -> ProcessOutput {
        guard let exec = execs[id] else {
            throw RuntimeError.containerNotFound(ContainerID(id.rawValue))
        }
        let exitStatus = try await exec.process.wait()
        return exec.output.output(exitCode: exitStatus.exitCode)
    }

    public func execOutputStream(for id: ExecID) throws -> AsyncStream<ProcessOutputChunk> {
        guard let exec = execs[id] else {
            throw RuntimeError.containerNotFound(ContainerID(id.rawValue))
        }
        return exec.output.stream()
    }

    public func writeExecStdin(_ data: Data, to id: ExecID) throws {
        guard let input = execs[id]?.input else {
            throw AppleRuntimeError.stdinUnavailable(ContainerID(id.rawValue))
        }
        input.write(data)
    }

    public func closeExecStdin(for id: ExecID) throws {
        guard let input = execs[id]?.input else {
            throw AppleRuntimeError.stdinUnavailable(ContainerID(id.rawValue))
        }
        input.finish()
    }

    public func resizeExec(_ id: ExecID, to size: RuntimeTerminalSize) async throws {
        guard let exec = execs[id] else { throw RuntimeError.containerNotFound(ContainerID(id.rawValue)) }
        try await exec.process.resize(to: Terminal.Size(width: size.columns, height: size.rows))
    }

    public func destroy(_ containerID: ContainerID) async throws {
        guard let container = containers[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        if running.contains(containerID) {
            try await container.stop()
            running.remove(containerID)
        }
        try manager.delete(containerID.rawValue)
        containers.removeValue(forKey: containerID)
        outputCaptures.removeValue(forKey: containerID)
        inputRelays.removeValue(forKey: containerID)?.finish()
        execs = execs.filter { $0.value.containerID != containerID }
        networkEndpoints.removeValue(forKey: containerID)
        specifications.removeValue(forKey: containerID)
    }

    public func networkEndpoint(for containerID: ContainerID) throws -> RuntimeNetworkEndpoint? {
        guard containers[containerID] != nil else {
            throw RuntimeError.containerNotFound(containerID)
        }
        return networkEndpoints[containerID]
    }

    public func statistics(for containerID: ContainerID) async throws -> RuntimeStatistics {
        guard let container = containers[containerID], running.contains(containerID) else {
            throw RuntimeError.containerNotFound(containerID)
        }
        let statistics = try await container.statistics()
        let process = statistics.process.map {
            RuntimeProcessStatistics(current: $0.current, limit: $0.limit)
        }
        let memory = statistics.memory.map {
            RuntimeMemoryStatistics(
                usageBytes: $0.usageBytes,
                limitBytes: $0.limitBytes,
                cacheBytes: $0.cacheBytes
            )
        }
        let cpu = statistics.cpu.map {
            RuntimeCPUStatistics(
                usageUsec: $0.usageUsec,
                userUsec: $0.userUsec,
                systemUsec: $0.systemUsec,
                throttlingPeriods: $0.throttlingPeriods,
                throttledPeriods: $0.throttledPeriods,
                throttledTimeUsec: $0.throttledTimeUsec
            )
        }
        let blockIO: RuntimeBlockIOStatistics? = statistics.blockIO.map { blockIO in
            RuntimeBlockIOStatistics(
                readBytes: blockIO.devices.reduce(0) { $0 + $1.readBytes },
                writeBytes: blockIO.devices.reduce(0) { $0 + $1.writeBytes },
                readOperations: blockIO.devices.reduce(0) { $0 + $1.readOperations },
                writeOperations: blockIO.devices.reduce(0) { $0 + $1.writeOperations }
            )
        }
        let networks = statistics.networks?.map {
            RuntimeNetworkStatistics(
                interface: $0.interface,
                receivedPackets: $0.receivedPackets,
                transmittedPackets: $0.transmittedPackets,
                receivedBytes: $0.receivedBytes,
                transmittedBytes: $0.transmittedBytes,
                receivedErrors: $0.receivedErrors,
                transmittedErrors: $0.transmittedErrors
            )
        } ?? []
        return RuntimeStatistics(
            process: process,
            memory: memory,
            cpu: cpu,
            blockIO: blockIO,
            networks: networks
        )
    }

    /// Runs a process to completion, returns its captured output, and removes
    /// all VM/runtime files even if creating or starting the process fails.
    public func run(_ specification: RuntimeSpecification) async throws -> ProcessOutput {
        try await prepare(specification)
        do {
            try await start(specification.containerID)
            let output = try await wait(specification.containerID)
            try await destroy(specification.containerID)
            return output
        } catch {
            // A failed startup can leave Containerization resources on disk. Its
            // deletion API is safe after a failed create/start, so make cleanup
            // part of this vertical slice's contract rather than a CLI concern.
            try? await stop(specification.containerID)
            try? await destroy(specification.containerID)
            throw error
        }
    }
}

/// Entitlement-free macOS networking backed by Virtualization.framework's NAT
/// attachment. It intentionally does not create a vmnet network or program a
/// host bridge/iptables rule set.
private struct EntitlementFreeNATNetwork: Network {
    private let subnet: CIDRv4
    private let gateway: ContainerizationExtras.IPv4Address
    private var nextAddress: UInt32
    private var allocations: [String: ContainerizationExtras.IPv4Address] = [:]

    init() throws {
        self.subnet = try CIDRv4("192.168.64.0/24")
        self.gateway = try ContainerizationExtras.IPv4Address("192.168.64.1")
        self.nextAddress = try ContainerizationExtras.IPv4Address("192.168.64.2").value
    }

    mutating func createInterface(_ id: String) throws -> (any Interface)? {
        guard allocations[id] == nil else {
            throw RuntimeError.duplicateContainer(ContainerID(id))
        }
        let address = ContainerizationExtras.IPv4Address(nextAddress)
        guard subnet.contains(address), address != subnet.upper else {
            throw RuntimeNetworkError.addressPoolExhausted
        }
        nextAddress += 1
        allocations[id] = address
        return NATInterface(
            ipv4Address: try CIDRv4(address, prefix: subnet.prefix),
            ipv4Gateway: gateway
        )
    }

    mutating func releaseInterface(_ id: String) throws {
        allocations.removeValue(forKey: id)
    }
}

private enum RuntimeNetworkError: Error, Sendable {
    case addressPoolExhausted
}

private struct PreparedExec {
    let containerID: ContainerID
    let process: LinuxProcess
    let output: ProcessOutputCapture
    let input: ProcessInputRelay?
}

public enum AppleRuntimeError: Error, Equatable, Sendable {
    case kernelNotFound(URL)
    case emptyCommand
    case stdinUnavailable(ContainerID)
    case invalidCapability(String)
}

/// Synchronous `Writer` callbacks originate in Containerization's I/O relay,
/// outside the runtime actor. The lock makes the boundary explicit and lets the
/// actor read stdout/stderr only after `LinuxContainer.wait()` reports exit.
private final class ProcessOutputCapture: @unchecked Sendable {
    private let relay = ProcessOutputRelay()
    lazy var stdout = LockedWriter(stream: .stdout, relay: relay)
    lazy var stderr = LockedWriter(stream: .stderr, relay: relay)

    func output(exitCode: Int32) -> ProcessOutput {
        let result = ProcessOutput(
            stdout: relay.data(for: .stdout),
            stderr: relay.data(for: .stderr),
            exitCode: exitCode
        )
        relay.finish()
        return result
    }

    func stream() -> AsyncStream<ProcessOutputChunk> {
        relay.stream()
    }

    func snapshot() -> [ProcessOutputChunk] {
        relay.snapshot()
    }

}

private final class ProcessOutputRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()
    private var chunks: [ProcessOutputChunk] = []
    private var continuations: [UUID: AsyncStream<ProcessOutputChunk>.Continuation] = [:]
    private var finished = false

    func append(_ chunk: ProcessOutputChunk) {
        let subscribers = lock.withLock { () -> [AsyncStream<ProcessOutputChunk>.Continuation] in
            switch chunk.stream {
            case .stdout: stdout.append(chunk.data)
            case .stderr: stderr.append(chunk.data)
            }
            chunks.append(chunk)
            return Array(continuations.values)
        }
        for subscriber in subscribers {
            subscriber.yield(chunk)
        }
    }

    func data(for stream: ProcessOutputStream) -> Data {
        lock.withLock {
            switch stream {
            case .stdout: stdout
            case .stderr: stderr
            }
        }
    }

    func snapshot() -> [ProcessOutputChunk] {
        lock.withLock { chunks }
    }

    func stream() -> AsyncStream<ProcessOutputChunk> {
        let identifier = UUID()
        return AsyncStream { continuation in
            let alreadyFinished = lock.withLock { () -> Bool in
                for chunk in chunks {
                    continuation.yield(chunk)
                }
                if !finished {
                    continuations[identifier] = continuation
                }
                return finished
            }
            if alreadyFinished {
                continuation.finish()
            }
            continuation.onTermination = { [weak self] _ in
                _ = self?.lock.withLock {
                    self?.continuations.removeValue(forKey: identifier)
                }
            }
        }
    }

    func finish() {
        let subscribers = lock.withLock { () -> [AsyncStream<ProcessOutputChunk>.Continuation] in
            finished = true
            defer { continuations.removeAll() }
            return Array(continuations.values)
        }
        for subscriber in subscribers {
            subscriber.finish()
        }
    }
}

private final class LockedWriter: Writer, @unchecked Sendable {
    private let stream: ProcessOutputStream
    private let relay: ProcessOutputRelay

    init(stream: ProcessOutputStream, relay: ProcessOutputRelay) {
        self.stream = stream
        self.relay = relay
    }

    func write(_ data: Data) throws {
        relay.append(ProcessOutputChunk(stream: stream, data: data))
    }

    func close() throws {}
}

private final class ProcessInputRelay: ReaderStream, @unchecked Sendable {
    private let streamAndContinuation = AsyncStream<Data>.makeStream()

    func stream() -> AsyncStream<Data> {
        streamAndContinuation.stream
    }

    func write(_ data: Data) {
        streamAndContinuation.continuation.yield(data)
    }

    func finish() {
        streamAndContinuation.continuation.finish()
    }
}
