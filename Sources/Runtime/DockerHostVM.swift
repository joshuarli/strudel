import Foundation
import SmolVMSDK

/// Configuration for the one persistent smolvm that owns Strudel's Docker
/// endpoint. Docker itself runs in this guest; the host never launches a
/// `smolvm` executable or a host Docker daemon.
public struct DockerHostConfiguration: Sendable, Equatable {
    public static let machineName = "strudel-docker-host-v1"
    /// smolvm's dedicated Docker bridge proxies this guest path over vsock to
    /// `socketPath`. Unlike a generic published socket, the bridge follows the
    /// guest daemon across its persistent execution namespace.
    public static let guestDockerSocket = "/var/run/docker.sock"
    public static let defaultStorageGiB: UInt64 = 20

    public let stateDirectory: URL
    public let socketPath: URL
    /// A host directory mirrored at the same absolute path in the Docker guest.
    /// Docker Compose resolves bind mounts before it reaches the daemon, so
    /// preserving that spelling is the narrow, explicit way to make project
    /// bind mounts usable without an API-rewriting proxy.
    public let composeRoot: URL?
    public let publishedPorts: [SmolVMPortMapping]

    public init(
        stateDirectory: URL,
        socketPath: URL,
        composeRoot: URL? = nil,
        publishedPorts: [SmolVMPortMapping] = []
    ) throws {
        let normalizedSocketPath = socketPath.standardizedFileURL
        // Darwin's sockaddr_un.sun_path holds 104 bytes including its NUL
        // terminator. Validate here so failure is deterministic rather than a
        // delayed libkrun/vsock bind error during VM boot.
        guard normalizedSocketPath.path.utf8.count <= 103 else {
            throw DockerHostVMError.socketPathTooLong(normalizedSocketPath.path)
        }

        let normalizedComposeRoot = composeRoot?.standardizedFileURL
        if let normalizedComposeRoot {
            guard (try? FileManager.default.contentsOfDirectory(
                atPath: normalizedComposeRoot.path
            )) != nil else {
                throw DockerHostVMError.composeRootUnavailable(normalizedComposeRoot.path)
            }
        }

        self.stateDirectory = stateDirectory.standardizedFileURL
        self.socketPath = normalizedSocketPath
        self.composeRoot = normalizedComposeRoot
        self.publishedPorts = publishedPorts
    }

    /// The smolvm record is deliberately bare. `dockerd` needs a privileged
    /// Linux guest rather than an OCI workload container, and its `overlay2`
    /// data must live on smolvm's ext4 storage disk, never the agent rootfs
    /// overlay.
    public var machineSpecification: SmolVMMachineSpecification {
        SmolVMMachineSpecification(
            name: Self.machineName,
            image: nil,
            mounts: composeRoot.map {
                [SmolVMHostMount(source: $0, target: $0.path, readOnly: false)]
            } ?? [],
            ports: publishedPorts,
            dockerSocket: socketPath,
            resources: SmolVMResources(
                cpus: 2,
                memoryMiB: 2_048,
                network: true,
                storageGiB: Self.defaultStorageGiB
            ),
            persistent: true
        )
    }

    /// Idempotently starts the Docker Engine baked into the agent rootfs and
    /// waits until its Unix socket accepts requests. Keeping the package in the
    /// rootfs makes first boot independent of guest network egress. `dockerd`
    /// is backgrounded from smolvm's persistent exec container, a lifecycle
    /// model upstream smolvm documents for Docker, k3d, and other durable guest
    /// daemons.
    public var bootstrapCommand: [String] {
        [
            "/bin/sh",
            "-ceu",
            """
            command -v dockerd >/dev/null 2>&1 || {
              echo 'dockerd is absent from the staged smolvm agent rootfs; rebuild it with scripts/build-agent-rootfs.sh' >&2
              exit 1
            }
            mkdir -p /storage/docker /var/lib/docker
            if ! grep -qs ' /var/lib/docker ' /proc/mounts; then
              mount --bind /storage/docker /var/lib/docker
            fi
            if ! docker info >/dev/null 2>&1; then
              rm -f /var/run/docker.pid
              dockerd --host=unix:///var/run/docker.sock --data-root=/storage/docker --storage-driver=overlay2 >/storage/dockerd.log 2>&1 &
            fi
            attempt=0
            until docker info >/dev/null 2>&1; do
              attempt=$((attempt + 1))
              if [ "$attempt" -ge 60 ]; then
                cat /storage/dockerd.log >&2 || true
                exit 1
              fi
              sleep 1
            done
            """,
        ]
    }
}

public enum DockerHostVMError: Error, Equatable, Sendable, LocalizedError {
    case socketPathTooLong(String)
    case socketPathOccupied(String)
    case socketPathUnavailable(String)
    case composeRootUnavailable(String)
    case endpointChanged(expected: String, actual: String)
    case bootstrapFailed(exitCode: Int32, output: String)

    public var errorDescription: String? {
        switch self {
        case let .socketPathTooLong(path):
            "the Docker socket path exceeds Darwin's 103-byte Unix socket limit: \(path)"
        case let .socketPathOccupied(path):
            "the Docker socket path is occupied by a non-socket file: \(path)"
        case let .socketPathUnavailable(path):
            "the persistent Docker-host VM is running but its socket is unavailable: \(path)"
        case let .composeRootUnavailable(path):
            "--compose-root must name an existing host directory: \(path)"
        case let .endpointChanged(expected, actual):
            "the persistent Docker-host VM is bound to \(expected), not requested endpoint \(actual)"
        case let .bootstrapFailed(exitCode, output):
            "Docker-host VM bootstrap exited \(exitCode): \(output)"
        }
    }
}

public struct DockerHostMachineStatus: Sendable, Equatable {
    public let running: Bool

    public init(running: Bool) {
        self.running = running
    }
}

public struct DockerHostCommandResult: Sendable, Equatable {
    public let exitCode: Int32
    public let output: Data

    public init(exitCode: Int32, output: Data) {
        self.exitCode = exitCode
        self.output = output
    }
}

/// The small test seam around the native SDK. It avoids making VM boot a unit
/// test prerequisite while keeping the durable machine and command contracts
/// explicit.
public protocol DockerHostMachine: Sendable {
    func status() async throws -> DockerHostMachineStatus
    func start() async throws
    func run(command: [String]) async throws -> DockerHostCommandResult
    func stop() async throws
}

public protocol DockerHostMachineRuntime: Sendable {
    func openOrCreateMachine(
        _ specification: SmolVMMachineSpecification
    ) async throws -> any DockerHostMachine
}

/// Starts and reconnects to the persistent Docker-host VM. The endpoint is
/// smolvm's direct Unix-socket bridge, so the Docker client talks to guest
/// `dockerd` without an HTTP shim, Engine fallback, or host daemon.
public actor DockerHostVM {
    private static let configurationFilename = "docker-host.json"

    private let runtime: any DockerHostMachineRuntime
    public let configuration: DockerHostConfiguration
    private var machine: (any DockerHostMachine)?

    public init(runtime: any DockerHostMachineRuntime, configuration: DockerHostConfiguration) {
        self.runtime = runtime
        self.configuration = configuration
    }

    @discardableResult
    public func start() async throws -> URL {
        try persistAndValidateEndpoint()
        let openedMachine = try await runtime.openOrCreateMachine(configuration.machineSpecification)
        let status = try await openedMachine.status()
        if status.running {
            guard isUnixSocket(at: configuration.socketPath) else {
                throw DockerHostVMError.socketPathUnavailable(configuration.socketPath.path)
            }
        } else {
            try removeStaleSocketIfPresent()
            try await openedMachine.start()
        }

        let result = try await openedMachine.run(command: configuration.bootstrapCommand)
        guard result.exitCode == 0 else {
            throw DockerHostVMError.bootstrapFailed(
                exitCode: result.exitCode,
                output: String(decoding: result.output, as: UTF8.self)
            )
        }
        guard isUnixSocket(at: configuration.socketPath) else {
            throw DockerHostVMError.socketPathUnavailable(configuration.socketPath.path)
        }
        machine = openedMachine
        return configuration.socketPath
    }

    /// A clean shutdown is available to embedding applications and tests. The
    /// command-line daemon normally preserves this VM across host restarts.
    public func stop() async throws {
        guard let machine else { return }
        try await machine.stop()
        self.machine = nil
    }

    private func persistAndValidateEndpoint() throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: configuration.stateDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(
            at: configuration.socketPath.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let recordURL = configuration.stateDirectory.appendingPathComponent(Self.configurationFilename)
        if fileManager.fileExists(atPath: recordURL.path) {
            let data = try Data(contentsOf: recordURL)
            let record = try JSONDecoder().decode(EndpointRecord.self, from: data)
            guard record.socketPath == configuration.socketPath.path else {
                throw DockerHostVMError.endpointChanged(
                    expected: record.socketPath,
                    actual: configuration.socketPath.path
                )
            }
            guard record.composeRoot == configuration.composeRoot?.path,
                  record.publishedPorts == configuration.publishedPorts else {
                throw DockerHostVMError.endpointChanged(
                    expected: record.description,
                    actual: EndpointRecord(configuration: configuration).description
                )
            }
            return
        }

        let data = try JSONEncoder().encode(EndpointRecord(configuration: configuration))
        try data.write(to: recordURL, options: .atomic)
    }

    private func removeStaleSocketIfPresent() throws {
        let fileManager = FileManager.default
        let path = configuration.socketPath.path
        guard fileManager.fileExists(atPath: path) else { return }
        guard isUnixSocket(at: configuration.socketPath) else {
            throw DockerHostVMError.socketPathOccupied(path)
        }
        try fileManager.removeItem(at: configuration.socketPath)
    }

    private func isUnixSocket(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType) == .socket
    }
}

/// Native implementation used by the daemon. The calls cross only the
/// versioned smolvm C ABI loaded by `SmolVMSDK`.
public struct SmolVMDockerHostMachineRuntime: DockerHostMachineRuntime, Sendable {
    private let runtime: SmolVMRuntime

    public init(runtime: SmolVMRuntime) {
        self.runtime = runtime
    }

    public func openOrCreateMachine(
        _ specification: SmolVMMachineSpecification
    ) async throws -> any DockerHostMachine {
        let runtime = runtime
        return try await Task.detached {
            let machine = try runtime.openOrCreateMachine(specification)
            return SmolVMDockerHostMachine(machine: machine)
        }.value
    }
}

private final class SmolVMDockerHostMachine: DockerHostMachine, @unchecked Sendable {
    private let machine: SmolVMMachine

    init(machine: SmolVMMachine) {
        self.machine = machine
    }

    func status() async throws -> DockerHostMachineStatus {
        let machine = machine
        return try await Task.detached {
            DockerHostMachineStatus(running: try machine.status().running)
        }.value
    }

    func start() async throws {
        let machine = machine
        try await Task.detached { try machine.start() }.value
    }

    func run(command: [String]) async throws -> DockerHostCommandResult {
        let machine = machine
        let execution = machine.prepareExecution(SmolVMExecutionSpecification(command: command))
        try execution.start()
        let stream = try execution.output()
        let outputTask = Task { () throws -> Data in
            var output = Data()
            for try await event in stream {
                switch event {
                case let .stdout(data), let .stderr(data):
                    output.append(data)
                }
            }
            return output
        }
        let exitCode = try await execution.wait()
        return DockerHostCommandResult(exitCode: exitCode, output: try await outputTask.value)
    }

    func stop() async throws {
        let machine = machine
        try await Task.detached { try machine.stop() }.value
    }
}

private struct EndpointRecord: Codable, Sendable, Equatable, CustomStringConvertible {
    let socketPath: String
    let composeRoot: String?
    let publishedPorts: [SmolVMPortMapping]

    init(configuration: DockerHostConfiguration) {
        socketPath = configuration.socketPath.path
        composeRoot = configuration.composeRoot?.path
        publishedPorts = configuration.publishedPorts
    }

    var description: String {
        let root = composeRoot ?? "none"
        let ports = publishedPorts.map { "\($0.host):\($0.guest)" }.joined(separator: ",")
        return "socket=\(socketPath), compose-root=\(root), publish-ports=\(ports)"
    }
}
