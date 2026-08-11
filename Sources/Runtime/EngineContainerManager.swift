import EngineModel
import Foundation

/// The authoritative Engine lifecycle coordinator for Docker containers.
///
/// It owns API-facing records and translates their validated transitions to the
/// native runtime. The runtime remains responsible for VM resources; this
/// actor keeps Docker identity independent from that implementation detail.
public actor EngineContainerManager {
    private let runtime: any Runtime
    private var records: [ContainerID: ContainerRecord] = [:]
    private var specifications: [ContainerID: RuntimeSpecification] = [:]
    private var prepared: Set<ContainerID> = []
    private var identifiersByName: [ContainerName: ContainerID] = [:]
    private var exitObservers: [ContainerID: Task<Void, Never>] = [:]
    private var completedOutput: [ContainerID: ProcessOutput] = [:]
    private var outputWaiters: [ContainerID: [CheckedContinuation<ProcessOutput, Error>]] = [:]
    private var execs: [ExecID: ManagedExec] = [:]
    private var restartAttempts: [ContainerID: Int] = [:]
    private var restartTasks: [ContainerID: Task<Void, Never>] = [:]

    public init(runtime: any Runtime) {
        self.runtime = runtime
    }

    public func create(
        id: ContainerID,
        name: ContainerName,
        image: ImageReference,
        labels: [String: String] = [:],
        command: [String],
        io: ContainerIOConfiguration = ContainerIOConfiguration(),
        networking: Bool = true,
        publishedPorts: [PublishedPort] = [],
        nativeImage: ImageReference? = nil,
        hostEntries: [RuntimeHostEntry] = [],
        environment: [String]? = nil,
        workingDirectory: String? = nil,
        user: String? = nil,
        hostname: String? = nil,
        mounts: [RuntimeMount] = [],
        resources: ContainerResourceConfiguration = ContainerResourceConfiguration(),
        rootfsReadOnly: Bool = false,
        shmSizeInBytes: UInt64? = nil,
        sysctls: [String: String] = [:],
        capAdd: [String] = [],
        capDrop: [String] = [],
        noNewPrivileges: Bool = false,
        initProcess: Bool = false,
        dnsServers: [String] = [],
        dnsSearchDomains: [String] = [],
        dnsOptions: [String] = [],
        logDriver: ContainerLogDriver = .jsonFile,
        restartPolicy: ContainerRestartPolicy = ContainerRestartPolicy()
    ) async throws -> ContainerRecord {
        guard records[id] == nil else {
            throw EngineContainerManagerError.duplicateID(id)
        }
        guard identifiersByName[name] == nil else {
            throw EngineContainerManagerError.duplicateName(name)
        }

        let persistedMounts = try mounts.map {
            try ContainerMount(
                sourcePath: $0.source.path,
                destinationPath: $0.destination,
                readOnly: $0.readOnly,
                kind: $0.kind == .tmpfs ? .tmpfs : .host,
                options: $0.options
            )
        }
        let runtimeConfiguration = ContainerRuntimeConfiguration(
            networking: networking,
            publishedPorts: publishedPorts,
            nativeImage: nativeImage,
            environment: environment,
            workingDirectory: workingDirectory,
            user: user,
            hostname: hostname,
            mounts: persistedMounts,
            resources: resources,
            rootfsReadOnly: rootfsReadOnly,
            shmSizeInBytes: shmSizeInBytes,
            sysctls: sysctls,
            capAdd: capAdd,
            capDrop: capDrop,
            noNewPrivileges: noNewPrivileges,
            initProcess: initProcess,
            dnsServers: dnsServers,
            dnsSearchDomains: dnsSearchDomains,
            dnsOptions: dnsOptions,
            logDriver: logDriver,
            restartPolicy: restartPolicy
        )
        let record = try ContainerRecord(
            id: id,
            name: name,
            image: image,
            labels: labels,
            command: command,
            io: io,
            runtimeConfiguration: runtimeConfiguration
        )
        let specification = RuntimeSpecification(
            containerID: id,
            image: image,
            command: command,
            io: io,
            networking: networking,
            publishedPorts: runtimeConfiguration.publishedPorts,
            nativeImage: runtimeConfiguration.nativeImage,
            hostEntries: hostEntries,
            environment: runtimeConfiguration.environment,
            workingDirectory: runtimeConfiguration.workingDirectory,
            user: runtimeConfiguration.user,
            hostname: runtimeConfiguration.hostname,
            mounts: runtimeConfiguration.mounts.map(Self.runtimeMount(from:)),
            resources: runtimeConfiguration.resources,
            rootfsReadOnly: runtimeConfiguration.rootfsReadOnly,
            shmSizeInBytes: runtimeConfiguration.shmSizeInBytes,
            sysctls: runtimeConfiguration.sysctls,
            capAdd: runtimeConfiguration.capAdd,
            capDrop: runtimeConfiguration.capDrop,
            noNewPrivileges: runtimeConfiguration.noNewPrivileges,
            initProcess: runtimeConfiguration.initProcess,
            dnsServers: runtimeConfiguration.dnsServers,
            dnsSearchDomains: runtimeConfiguration.dnsSearchDomains,
            dnsOptions: runtimeConfiguration.dnsOptions
        )
        try await runtime.prepare(specification)
        records[id] = record
        specifications[id] = specification
        prepared.insert(id)
        identifiersByName[name] = id
        return record
    }

    /// Restores metadata for a container whose native resources are not
    /// reconstructed until a future runtime preparation. A process observed
    /// as running when the daemon died is conservatively marked dead rather
    /// than reported as alive without a guest behind it.
    public func restore(_ input: ContainerRecord) async throws {
        guard records[input.id] == nil else {
            throw EngineContainerManagerError.duplicateID(input.id)
        }
        guard identifiersByName[input.name] == nil else {
            throw EngineContainerManagerError.duplicateName(input.name)
        }
        var record = input
        if record.state == .running || record.state == .paused || record.state == .restarting {
            try record.markDead()
        }
        let specification = RuntimeSpecification(
            containerID: record.id,
            image: record.image,
            command: record.command,
            io: record.io,
            networking: record.runtimeConfiguration.networking,
            publishedPorts: record.runtimeConfiguration.publishedPorts,
            nativeImage: record.runtimeConfiguration.nativeImage,
            environment: record.runtimeConfiguration.environment,
            workingDirectory: record.runtimeConfiguration.workingDirectory,
            user: record.runtimeConfiguration.user,
            hostname: record.runtimeConfiguration.hostname,
            mounts: record.runtimeConfiguration.mounts.map(Self.runtimeMount(from:)),
            resources: record.runtimeConfiguration.resources,
            rootfsReadOnly: record.runtimeConfiguration.rootfsReadOnly,
            shmSizeInBytes: record.runtimeConfiguration.shmSizeInBytes,
            sysctls: record.runtimeConfiguration.sysctls,
            capAdd: record.runtimeConfiguration.capAdd,
            capDrop: record.runtimeConfiguration.capDrop,
            noNewPrivileges: record.runtimeConfiguration.noNewPrivileges,
            initProcess: record.runtimeConfiguration.initProcess,
            dnsServers: record.runtimeConfiguration.dnsServers,
            dnsSearchDomains: record.runtimeConfiguration.dnsSearchDomains,
            dnsOptions: record.runtimeConfiguration.dnsOptions
        )
        records[record.id] = record
        specifications[record.id] = specification
        identifiersByName[record.name] = record.id
        guard record.state == .created || record.state == .exited else { return }
        do {
            try await runtime.prepare(specification)
            prepared.insert(record.id)
        } catch {
            // Recovery keeps durable metadata even if the native guest or
            // image is temporarily unavailable. Starting retries preparation.
        }
    }

    public func networkEndpoint(for selector: ContainerSelector) async throws -> RuntimeNetworkEndpoint? {
        try await runtime.networkEndpoint(for: resolve(selector))
    }

    public func publishesPortsNatively() async -> Bool {
        await runtime.publishesPortsNatively()
    }

    private static func runtimeMount(from mount: ContainerMount) -> RuntimeMount {
        RuntimeMount(
            source: URL(fileURLWithPath: mount.sourcePath),
            destination: mount.destinationPath,
            readOnly: mount.readOnly,
            kind: mount.kind == .tmpfs ? .tmpfs : .host,
            options: mount.options
        )
    }

    public func statistics(for selector: ContainerSelector) async throws -> RuntimeStatistics {
        try await runtime.statistics(for: resolve(selector))
    }

    public func updateRestartPolicy(
        _ policy: ContainerRestartPolicy,
        for selector: ContainerSelector
    ) throws -> ContainerRecord {
        let id = try resolve(selector)
        guard var record = records[id] else {
            throw EngineContainerManagerError.notFound(selector)
        }
        record.setRestartPolicy(policy)
        if policy.name == .no {
            restartTasks.removeValue(forKey: id)?.cancel()
            restartAttempts.removeValue(forKey: id)
            if record.state == .restarting {
                try? record.markExited(code: record.exitCode ?? 0)
            }
        }
        records[id] = record
        return record
    }

    public func start(_ selector: ContainerSelector) async throws -> ContainerRecord {
        let id = try resolve(selector)
        guard var record = records[id] else {
            throw EngineContainerManagerError.notFound(selector)
        }

        restartTasks.removeValue(forKey: id)?.cancel()
        if !prepared.contains(id), let specification = specifications[id] {
            try await runtime.prepare(specification)
            prepared.insert(id)
        }
        try await runtime.start(id)
        do {
            try record.markRunning()
        } catch {
            // A native start that succeeds but cannot be represented by our
            // state machine is an invariant violation. Stop it before exposing
            // a misleading Docker state to clients.
            try? await runtime.stop(id)
            throw error
        }
        records[id] = record
        restartAttempts.removeValue(forKey: id)
        observeExit(for: id)
        return record
    }

    public func restart(_ selector: ContainerSelector) async throws -> ContainerRecord {
        let id = try resolve(selector)
        guard var record = records[id], specifications[id] != nil else {
            throw EngineContainerManagerError.notFound(selector)
        }
        exitObservers.removeValue(forKey: id)?.cancel()
        restartTasks.removeValue(forKey: id)?.cancel()
        restartAttempts.removeValue(forKey: id)
        if record.state == .running {
            try record.markExited(code: 0)
        }
        try await runtime.restart(id)
        try record.markRunning()
        records[id] = record
        completedOutput.removeValue(forKey: id)
        observeExit(for: id)
        return record
    }

    public func stop(_ selector: ContainerSelector) async throws -> ContainerRecord {
        let id = try resolve(selector)
        guard var record = records[id] else {
            throw EngineContainerManagerError.notFound(selector)
        }
        guard record.state == .running || record.state == .restarting else {
            throw EngineContainerManagerError.notRunning(id, state: record.state)
        }

        exitObservers.removeValue(forKey: id)?.cancel()
        restartTasks.removeValue(forKey: id)?.cancel()
        if record.state == .running {
            try await runtime.stop(id)
        }
        // smolvm stops a running VM by terminating its workload. Its stop
        // command does not vend that workload's status, so use Docker's
        // conventional forced-termination status until the signal path owns it.
        try record.markExited(code: 137)
        records[id] = record
        restartAttempts.removeValue(forKey: id)
        return record
    }

    public func remove(_ selector: ContainerSelector, force: Bool = false) async throws {
        let id = try resolve(selector)
        guard var record = records[id] else {
            throw EngineContainerManagerError.notFound(selector)
        }
        restartTasks.removeValue(forKey: id)?.cancel()
        exitObservers.removeValue(forKey: id)?.cancel()
        if record.state == .running {
            guard force else {
                throw EngineContainerManagerError.runningContainerCannotBeRemoved(id)
            }
            try await runtime.stop(id)
            try record.markExited(code: 137)
            records[id] = record
        } else if record.state == .restarting {
            try record.markExited(code: 137)
            records[id] = record
        }
        try record.validateRemoval()
        completedOutput.removeValue(forKey: id)
        let outputWaiters = outputWaiters.removeValue(forKey: id) ?? []
        for waiter in outputWaiters {
            waiter.resume(throwing: RuntimeError.containerNotFound(id))
        }
        do {
            try await runtime.destroy(id)
        } catch RuntimeError.containerNotFound {
            // Metadata restored after a daemon restart may not have a native
            // guest object. Removing that stale runtime identity is still a
            // valid Docker operation.
        }
        records.removeValue(forKey: id)
        specifications.removeValue(forKey: id)
        prepared.remove(id)
        restartAttempts.removeValue(forKey: id)
        identifiersByName.removeValue(forKey: record.name)
    }

    public func inspect(_ selector: ContainerSelector) throws -> ContainerRecord {
        let id = try resolve(selector)
        guard let record = records[id] else {
            throw EngineContainerManagerError.notFound(selector)
        }
        return record
    }

    public func list(includeStopped: Bool) -> [ContainerRecord] {
        records.values
            .filter { includeStopped || $0.state == .running }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// Resolves Docker's user-facing selectors, including an unambiguous ID
    /// prefix. Prefix handling belongs beside the authoritative record index so
    /// no API route can accidentally choose a different matching container.
    public func selector(matching value: String) throws -> ContainerSelector {
        if let name = try? ContainerName(value), identifiersByName[name] != nil {
            return .name(name)
        }
        let matchingIDs = records.keys.filter { $0.rawValue.hasPrefix(value) }
        switch matchingIDs.count {
        case 1:
            return .id(matchingIDs[0])
        case 0:
            throw EngineContainerManagerError.notFound(.id(ContainerID(value)))
        default:
            throw EngineContainerManagerError.ambiguousIDPrefix(value)
        }
    }

    /// Waits for the initial process output without changing lifecycle state.
    /// Attach handlers call this after upgrading their connection; the exit
    /// observer resumes every attached client when smolvm drains I/O.
    public func output(for selector: ContainerSelector) async throws -> ProcessOutput {
        let id = try resolve(selector)
        if let output = completedOutput[id] {
            return output
        }
        return try await withCheckedThrowingContinuation { continuation in
            outputWaiters[id, default: []].append(continuation)
        }
    }

    /// Returns the native process output stream, including output emitted before
    /// subscription. The runtime owns the writer boundary; this actor owns
    /// Docker selector resolution and prevents routes from bypassing it.
    public func outputStream(for selector: ContainerSelector) async throws -> AsyncStream<ProcessOutputChunk> {
        let id = try resolve(selector)
        if records[id]?.runtimeConfiguration.logDriver == ContainerLogDriver.none {
            return AsyncStream { $0.finish() }
        }
        return try await runtime.outputStream(for: id)
    }

    public func outputSnapshot(for selector: ContainerSelector) async throws -> [ProcessOutputChunk] {
        let id = try resolve(selector)
        if records[id]?.runtimeConfiguration.logDriver == ContainerLogDriver.none {
            return []
        }
        return try await runtime.outputSnapshot(for: id)
    }

    public func logDriver(for selector: ContainerSelector) throws -> ContainerLogDriver {
        let id = try resolve(selector)
        guard let record = records[id] else {
            throw EngineContainerManagerError.notFound(selector)
        }
        return record.runtimeConfiguration.logDriver
    }

    public func writeStdin(_ data: Data, to selector: ContainerSelector) async throws {
        let id = try resolve(selector)
        try await runtime.writeStdin(data, to: id)
    }

    public func closeStdin(for selector: ContainerSelector) async throws {
        let id = try resolve(selector)
        try await runtime.closeStdin(for: id)
    }

    public func signal(_ signal: Int32, to selector: ContainerSelector) async throws {
        let id = try resolve(selector)
        guard records[id]?.state == .running else {
            throw EngineContainerManagerError.notRunning(id, state: records[id]?.state ?? .dead)
        }
        try await runtime.signal(signal, to: id)
    }

    public func resize(_ size: RuntimeTerminalSize, for selector: ContainerSelector) async throws {
        try await runtime.resize(size, for: resolve(selector))
    }

    public func ioConfiguration(for selector: ContainerSelector) throws -> ContainerIOConfiguration {
        let id = try resolve(selector)
        guard let record = records[id] else {
            throw EngineContainerManagerError.notFound(selector)
        }
        return record.io
    }

    public func createExec(
        id: ExecID,
        in selector: ContainerSelector,
        command: [String],
        io: ContainerIOConfiguration
    ) async throws {
        let containerID = try resolve(selector)
        guard records[containerID]?.state == .running else {
            throw EngineContainerManagerError.notRunning(containerID, state: records[containerID]?.state ?? .dead)
        }
        guard execs[id] == nil else {
            throw EngineContainerManagerError.duplicateExec(id)
        }
        try await runtime.prepareExec(RuntimeExecSpecification(id: id, containerID: containerID, command: command, io: io))
        execs[id] = ManagedExec(containerID: containerID, command: command, io: io, state: .created, exitCode: nil)
    }

    /// Runs a healthcheck process without exposing it as a user-visible exec.
    /// The native runtime owns the process and its IO; this method only
    /// provides the exit status needed by Docker's health state machine.
    public func runHealthcheck(_ command: [String], for selector: ContainerSelector) async throws -> Int32 {
        let containerID = try resolve(selector)
        guard records[containerID]?.state == .running else {
            throw EngineContainerManagerError.notRunning(containerID, state: records[containerID]?.state ?? .dead)
        }
        let id = ExecID("health-" + UUID().uuidString.lowercased())
        let io = ContainerIOConfiguration()
        try await runtime.prepareExec(RuntimeExecSpecification(id: id, containerID: containerID, command: command, io: io))
        try await runtime.startExec(id)
        let output = try await runtime.waitExec(id)
        return output.exitCode
    }

    public func startExec(_ id: ExecID) async throws {
        guard var exec = execs[id] else { throw EngineContainerManagerError.execNotFound(id) }
        guard exec.state == .created else { throw EngineContainerManagerError.execNotStartable(id) }
        try await runtime.startExec(id)
        exec.state = .running
        execs[id] = exec
        observeExecExit(id)
    }

    public func execIOConfiguration(for id: ExecID) throws -> ContainerIOConfiguration {
        guard let exec = execs[id] else { throw EngineContainerManagerError.execNotFound(id) }
        return exec.io
    }

    public func execOutputStream(for id: ExecID) async throws -> AsyncStream<ProcessOutputChunk> {
        guard execs[id] != nil else { throw EngineContainerManagerError.execNotFound(id) }
        return try await runtime.execOutputStream(for: id)
    }

    public func writeExecStdin(_ data: Data, to id: ExecID) async throws {
        guard execs[id] != nil else { throw EngineContainerManagerError.execNotFound(id) }
        try await runtime.writeExecStdin(data, to: id)
    }

    public func closeExecStdin(for id: ExecID) async throws {
        guard execs[id] != nil else { throw EngineContainerManagerError.execNotFound(id) }
        try await runtime.closeExecStdin(for: id)
    }

    public func resizeExec(_ id: ExecID, to size: RuntimeTerminalSize) async throws {
        guard execs[id] != nil else { throw EngineContainerManagerError.execNotFound(id) }
        try await runtime.resizeExec(id, to: size)
    }

    public func inspectExec(_ id: ExecID) throws -> ManagedExecInspection {
        guard let exec = execs[id] else { throw EngineContainerManagerError.execNotFound(id) }
        return ManagedExecInspection(id: id, command: exec.command, io: exec.io, running: exec.state == .running, exitCode: exec.exitCode)
    }

    private func resolve(_ selector: ContainerSelector) throws -> ContainerID {
        switch selector {
        case .id(let id):
            guard records[id] != nil else {
                throw EngineContainerManagerError.notFound(selector)
            }
            return id
        case .name(let name):
            guard let id = identifiersByName[name] else {
                throw EngineContainerManagerError.notFound(selector)
            }
            return id
        }
    }

    private func observeExit(for id: ContainerID) {
        exitObservers[id]?.cancel()
        let runtime = runtime
        exitObservers[id] = Task { [weak self] in
            do {
                let output = try await runtime.wait(id)
                await self?.recordRuntimeExit(for: id, output: output)
            } catch is CancellationError {
                return
            } catch {
                await self?.recordRuntimeFailure(for: id)
            }
        }
    }

    private func recordRuntimeExit(for id: ContainerID, output: ProcessOutput) {
        exitObservers.removeValue(forKey: id)
        restartTasks.removeValue(forKey: id)?.cancel()
        completedOutput[id] = output
        if var record = records[id], record.state == .running {
            try? record.markExited(code: output.exitCode)
            let attempt = (restartAttempts[id] ?? 0) + 1
            let shouldRestart = record.runtimeConfiguration.restartPolicy.shouldRestart(
                exitCode: output.exitCode,
                attempt: attempt
            )
            if shouldRestart {
                try? record.markRestarting()
                restartAttempts[id] = attempt
            } else {
                restartAttempts.removeValue(forKey: id)
            }
            records[id] = record
            if shouldRestart {
                let runtime = runtime
                restartTasks[id] = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: 100_000_000)
                        guard !Task.isCancelled else { return }
                        await self?.restartAfterExit(id, runtime: runtime)
                    } catch is CancellationError {
                        return
                    } catch {
                        return
                    }
                }
            }
        }
        let waiters = outputWaiters.removeValue(forKey: id) ?? []
        for waiter in waiters {
            waiter.resume(returning: output)
        }
    }

    private func restartAfterExit(_ id: ContainerID, runtime: any Runtime) async {
        restartTasks.removeValue(forKey: id)
        guard var record = records[id], record.state == .restarting else { return }
        do {
            try await runtime.restart(id)
            try record.markRunning()
            records[id] = record
            completedOutput.removeValue(forKey: id)
            observeExit(for: id)
        } catch {
            try? record.markDead()
            records[id] = record
        }
    }

    private func recordRuntimeFailure(for id: ContainerID) {
        exitObservers.removeValue(forKey: id)
        let waiters = outputWaiters.removeValue(forKey: id) ?? []
        for waiter in waiters {
            waiter.resume(throwing: RuntimeError.unavailable)
        }
        guard var record = records[id], record.state == .running else {
            return
        }
        try? record.markDead()
        records[id] = record
    }

    private func observeExecExit(_ id: ExecID) {
        let runtime = runtime
        Task { [weak self] in
            let output = try? await runtime.waitExec(id)
            await self?.recordExecExit(id, output: output)
        }
    }

    private func recordExecExit(_ id: ExecID, output: ProcessOutput?) {
        guard var exec = execs[id] else { return }
        exec.state = .exited
        exec.exitCode = output?.exitCode
        execs[id] = exec
    }
}

private struct ManagedExec: Sendable {
    enum State: Sendable { case created, running, exited }
    let containerID: ContainerID
    let command: [String]
    let io: ContainerIOConfiguration
    var state: State
    var exitCode: Int32?
}

public struct ManagedExecInspection: Sendable, Equatable {
    public let id: ExecID
    public let command: [String]
    public let io: ContainerIOConfiguration
    public let running: Bool
    public let exitCode: Int32?
}

public enum EngineContainerManagerError: Error, Equatable, Sendable {
    case duplicateID(ContainerID)
    case duplicateName(ContainerName)
    case notFound(ContainerSelector)
    case notRunning(ContainerID, state: ContainerLifecycleState)
    case runningContainerCannotBeRemoved(ContainerID)
    case ambiguousIDPrefix(String)
    case duplicateExec(ExecID)
    case execNotFound(ExecID)
    case execNotStartable(ExecID)
}
