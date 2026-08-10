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
    private var identifiersByName: [ContainerName: ContainerID] = [:]
    private var exitObservers: [ContainerID: Task<Void, Never>] = [:]
    private var completedOutput: [ContainerID: ProcessOutput] = [:]
    private var outputWaiters: [ContainerID: [CheckedContinuation<ProcessOutput, Error>]] = [:]

    public init(runtime: any Runtime) {
        self.runtime = runtime
    }

    public func create(
        id: ContainerID,
        name: ContainerName,
        image: ImageReference,
        command: [String]
    ) async throws -> ContainerRecord {
        guard records[id] == nil else {
            throw EngineContainerManagerError.duplicateID(id)
        }
        guard identifiersByName[name] == nil else {
            throw EngineContainerManagerError.duplicateName(name)
        }

        let record = try ContainerRecord(id: id, name: name, image: image, command: command)
        try await runtime.prepare(
            RuntimeSpecification(containerID: id, image: image, command: command)
        )
        records[id] = record
        identifiersByName[name] = id
        return record
    }

    public func start(_ selector: ContainerSelector) async throws -> ContainerRecord {
        let id = try resolve(selector)
        guard var record = records[id] else {
            throw EngineContainerManagerError.notFound(selector)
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
        observeExit(for: id)
        return record
    }

    public func stop(_ selector: ContainerSelector) async throws -> ContainerRecord {
        let id = try resolve(selector)
        guard var record = records[id] else {
            throw EngineContainerManagerError.notFound(selector)
        }
        guard record.state == .running else {
            throw EngineContainerManagerError.notRunning(id, state: record.state)
        }

        try await runtime.stop(id)
        // Containerization stops a running VM by killing its workload. Its
        // public stop API does not vend that workload's status, so use Docker's
        // conventional forced-termination status until M3's signal path owns it.
        try record.markExited(code: 137)
        records[id] = record
        return record
    }

    public func remove(_ selector: ContainerSelector, force: Bool = false) async throws {
        let id = try resolve(selector)
        guard var record = records[id] else {
            throw EngineContainerManagerError.notFound(selector)
        }
        if record.state == .running {
            guard force else {
                throw EngineContainerManagerError.runningContainerCannotBeRemoved(id)
            }
            try await runtime.stop(id)
            try record.markExited(code: 137)
            records[id] = record
        }
        try record.validateRemoval()
        exitObservers.removeValue(forKey: id)?.cancel()
        completedOutput.removeValue(forKey: id)
        let outputWaiters = outputWaiters.removeValue(forKey: id) ?? []
        for waiter in outputWaiters {
            waiter.resume(throwing: RuntimeError.containerNotFound(id))
        }
        try await runtime.destroy(id)
        records.removeValue(forKey: id)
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
    /// observer resumes every attached client when Containerization drains I/O.
    public func output(for selector: ContainerSelector) async throws -> ProcessOutput {
        let id = try resolve(selector)
        if let output = completedOutput[id] {
            return output
        }
        return try await withCheckedThrowingContinuation { continuation in
            outputWaiters[id, default: []].append(continuation)
        }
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
        completedOutput[id] = output
        let waiters = outputWaiters.removeValue(forKey: id) ?? []
        for waiter in waiters {
            waiter.resume(returning: output)
        }
        guard var record = records[id], record.state == .running else {
            return
        }
        try? record.markExited(code: output.exitCode)
        records[id] = record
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
}

public enum EngineContainerManagerError: Error, Equatable, Sendable {
    case duplicateID(ContainerID)
    case duplicateName(ContainerName)
    case notFound(ContainerSelector)
    case notRunning(ContainerID, state: ContainerLifecycleState)
    case runningContainerCannotBeRemoved(ContainerID)
    case ambiguousIDPrefix(String)
}
