import Containerization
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
    private var preparing: Set<ContainerID> = []
    private var running: Set<ContainerID> = []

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
            network: nil
        )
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
        preparing.insert(specification.containerID)
        defer { preparing.remove(specification.containerID) }

        // `ContainerManager.create` is mutating and async. Swift intentionally
        // forbids passing an actor-isolated stored value `inout` across that
        // suspension point, so use its value semantics explicitly. M0 passes
        // `networking: false`; therefore this operation does not mutate shared
        // network allocation state before the updated manager is stored back.
        var manager = manager
        let image = try await manager.imageStore.pull(
            reference: specification.image.rawValue,
            platform: .current
        )
        let runtimeDirectory = manager.imageStore.path
            .appendingPathComponent("containers", isDirectory: true)
            .appendingPathComponent(specification.containerID.rawValue, isDirectory: true)
        let container: LinuxContainer
        do {
            container = try await manager.create(
                specification.containerID.rawValue,
                image: image,
                rootfsSizeInBytes: 1_073_741_824,
                networking: false
            ) { config in
                config.cpus = 1
                config.memoryInBytes = 512 * 1_024 * 1_024
                config.process.arguments = specification.command
                config.process.workingDirectory = "/"
                config.process.stdout = outputCapture.stdout
                config.process.stderr = outputCapture.stderr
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
        outputCaptures[specification.containerID] = outputCapture
    }

    public func start(_ containerID: ContainerID) async throws {
        guard let container = containers[containerID] else {
            throw RuntimeError.containerNotFound(containerID)
        }
        try await container.create()
        try await container.start()
        running.insert(containerID)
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
    }

    /// Runs a process to completion, returns its captured output, and removes
    /// all VM/runtime files even if creating or starting the process fails.
    public func run(_ specification: RuntimeSpecification) async throws -> ProcessOutput {
        try await prepare(specification)
        do {
            try await start(specification.containerID)
            guard let container = containers[specification.containerID],
                  let outputCapture = outputCaptures[specification.containerID] else {
                throw RuntimeError.containerNotFound(specification.containerID)
            }

            let exitStatus = try await container.wait()
            try await stop(specification.containerID)
            let output = outputCapture.output(exitCode: exitStatus.exitCode)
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

public enum AppleRuntimeError: Error, Equatable, Sendable {
    case kernelNotFound(URL)
    case emptyCommand
}

/// Synchronous `Writer` callbacks originate in Containerization's I/O relay,
/// outside the runtime actor. The lock makes the boundary explicit and lets the
/// actor read stdout/stderr only after `LinuxContainer.wait()` reports exit.
private final class ProcessOutputCapture: @unchecked Sendable {
    let stdout = LockedWriter()
    let stderr = LockedWriter()

    func output(exitCode: Int32) -> ProcessOutput {
        ProcessOutput(
            stdout: stdout.data,
            stderr: stderr.data,
            exitCode: exitCode
        )
    }
}

private final class LockedWriter: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    var data: Data {
        lock.withLock { storage }
    }

    func write(_ data: Data) throws {
        lock.withLock {
            storage.append(data)
        }
    }

    func close() throws {}
}
