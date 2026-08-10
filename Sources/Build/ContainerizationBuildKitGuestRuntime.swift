import Containerization
import ContainerizationExtras
import ContainerizationOS
import EngineModel
import Foundation
import SystemPackage

/// Runs the official rootless BuildKit image in its own Containerization VM.
///
/// The guest is deliberately separate from application containers. BuildKit's
/// OCI worker owns Dockerfile execution and its persistent cache; Strudel only
/// supplies the VM, an entitlement-free NAT interface, shared workspace, and a
/// relayed Unix socket. No Dockerfile parser or solver lives in this module.
public actor ContainerizationBuildKitGuestRuntime: BuildKitGuestRuntime {
    private static let containerIDPrefix = "strudel-buildkit-"
    private static let guestSocketPath = "/run/user/1000/buildkit/buildkitd.sock"
    private static let guestWorkspacePath = "/workspace"
    private static let guestCachePath = "/home/user/.local/share/buildkit"
    private static let rootfsSizeInBytes: UInt64 = 8 * 1_024 * 1_024 * 1_024

    private let kernelURL: URL
    private let initfsReference: String
    private var manager: ContainerManager?
    private var container: LinuxContainer?
    private var configuration: BuildKitConfiguration?
    private var relaySocket: URL?
    private var workspace: URL?

    public init(
        kernelURL: URL,
        initfsReference: String = "ghcr.io/apple/containerization/vminit:0.30.0"
    ) throws {
        guard kernelURL.isFileURL, kernelURL.path.hasPrefix("/"),
              FileManager.default.fileExists(atPath: kernelURL.path) else {
            throw BuildKitGuestRuntimeError.kernelNotFound(kernelURL)
        }
        self.kernelURL = kernelURL.standardizedFileURL
        self.initfsReference = initfsReference
    }

    public func start(configuration: BuildKitConfiguration) async throws -> BuildKitGuest {
        guard container == nil else {
            throw BuildKitGuestRuntimeError.alreadyRunning(configuration.identifier)
        }

        let fileManager = FileManager.default
        let stateRoot = configuration.stateDirectory.url
        let managerRoot = stateRoot.appendingPathComponent("container", isDirectory: true)
        let workspaceRoot = stateRoot.appendingPathComponent("workspace", isDirectory: true)
        let cacheRoot = stateRoot.appendingPathComponent("cache", isDirectory: true)
        try fileManager.createDirectory(at: managerRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: cacheRoot, withIntermediateDirectories: true)

        let relayPath = URL(
            fileURLWithPath: "/tmp/" + Self.containerIDPrefix + configuration.identifier.rawValue + ".sock"
        )
        try? fileManager.removeItem(at: relayPath)

        var nativeManager = try await ContainerManager(
            kernel: Kernel(path: kernelURL, platform: .linuxArm),
            initfsReference: initfsReference,
            root: managerRoot,
            network: try BuildKitNATNetwork()
        )
        let image = try await nativeManager.imageStore.pull(
            reference: configuration.image.rawValue,
            platform: .current
        )
        let nativeID = Self.containerIDPrefix + configuration.identifier.rawValue
        var nativeContainer: LinuxContainer?

        do {
            nativeContainer = try await nativeManager.create(
                nativeID,
                image: image,
                rootfsSizeInBytes: Self.rootfsSizeInBytes,
                networking: true
            ) { process in
                process.cpus = 2
                process.memoryInBytes = 4 * 1_024 * 1_024 * 1_024
                process.process.arguments = [
                    // ContainerManager starts the configured process directly;
                    // it does not re-apply the OCI image entrypoint after the
                    // command is overridden. The official rootless image's
                    // entrypoint is rootlesskit buildkitd, so preserve both
                    // stages explicitly or buildkitd exits before serving.
                    "/usr/bin/rootlesskit",
                    "/usr/bin/buildkitd",
                    "--addr", "unix://" + Self.guestSocketPath,
                    "--root", Self.guestCachePath,
                    "--oci-worker-rootless",
                    // The guest's root filesystem is itself backed by a VM
                    // block device; rootless overlayfs cannot mount executor
                    // files such as resolv.conf reliably on this nesting
                    // boundary. Native snapshots trade throughput for a
                    // portable rootless worker.
                    "--oci-worker-snapshotter=native",
                    "--oci-worker-no-process-sandbox",
                ]
                process.mounts.append(
                    Mount.share(
                        source: workspaceRoot.path,
                        destination: Self.guestWorkspacePath
                    )
                )
                process.mounts.append(
                    Mount.share(
                        source: cacheRoot.path,
                        destination: Self.guestCachePath
                    )
                )
                // VZNATNetworkDeviceAttachment routes traffic through the
                // host but does not serve DNS on the guest gateway address.
                // Containerization's default resolver is reachable through
                // that NAT path; do not inherit ContainerManager's gateway
                // resolver override here.
                process.dns = DNS()
                process.sockets = [
                    UnixSocketConfiguration(
                        source: URL(fileURLWithPath: Self.guestSocketPath),
                        destination: relayPath,
                        permissions: .ownerReadWrite,
                        direction: .outOf
                    )
                ]
            }
            guard let nativeContainer else {
                throw BuildKitGuestRuntimeError.containerWasNotCreated(nativeID)
            }
            try await nativeContainer.create()
            try await nativeContainer.start()
            try await waitForSocket(at: relayPath)
        } catch {
            if let nativeContainer {
                try? await nativeContainerStop(nativeContainer)
            }
            try? nativeManager.delete(nativeID)
            try? fileManager.removeItem(at: relayPath)
            throw error
        }

        guard let nativeContainer else {
            throw BuildKitGuestRuntimeError.containerWasNotCreated(nativeID)
        }
        manager = nativeManager
        container = nativeContainer
        self.configuration = configuration
        relaySocket = relayPath
        workspace = workspaceRoot
        return BuildKitGuest(
            identifier: configuration.identifier,
            endpoint: .unixSocket(try BuildKitSocketPath(url: relayPath))
        )
    }

    public func stop(_ guest: BuildKitGuest) async throws {
        guard let nativeContainer = container,
              let configuration,
              var nativeManager = manager else {
            throw BuildKitGuestRuntimeError.notRunning(guest.identifier)
        }
        guard guest.identifier == configuration.identifier else {
            throw BuildKitGuestRuntimeError.unexpectedGuest(guest.identifier)
        }

        let nativeID = Self.containerIDPrefix + configuration.identifier.rawValue
        try? await nativeContainerStop(nativeContainer)
        try nativeManager.delete(nativeID)
        if let relaySocket {
            try? FileManager.default.removeItem(at: relaySocket)
        }
        manager = nil
        container = nil
        self.configuration = nil
        relaySocket = nil
        workspace = nil
    }

    public func build(
        _ request: BuildKitBuildRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitBuildResult {
        try request.validateContextExists()
        guard let container, self.configuration?.identifier == configuration.identifier,
              let workspace else {
            throw BuildKitError.invalidOperation(.build, state: .stopped)
        }

        let buildID = UUID().uuidString.lowercased()
        let buildRoot = workspace.appendingPathComponent(buildID, isDirectory: true)
        let guestBuildRoot = Self.guestWorkspacePath + "/" + buildID
        let contextRoot = buildRoot.appendingPathComponent("context", isDirectory: true)
        let outputArchive = buildRoot.appendingPathComponent("image.tar", isDirectory: false)
        try FileManager.default.createDirectory(at: buildRoot, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: request.contextDirectory, to: contextRoot)

        let processID = "buildctl-" + buildID
        let process = try await container.exec(processID) { process in
            process.arguments = [
                "/usr/bin/buildctl",
                "--addr", "unix://" + Self.guestSocketPath,
                "build",
                "--frontend", "dockerfile.v0",
                "--local", "context=" + guestBuildRoot + "/context",
                "--local", "dockerfile=" + guestBuildRoot + "/context",
            ]
            if request.noCache {
                process.arguments.append("--no-cache")
            }
            process.arguments.append(contentsOf: [
                "--opt", "filename=" + request.dockerfile.rawValue,
            ])
            for (name, value) in request.buildArguments.sorted(by: { $0.key < $1.key }) {
                process.arguments.append(contentsOf: ["--opt", "build-arg:" + name + "=" + value])
            }
            if let target = request.target {
                process.arguments.append(contentsOf: ["--opt", "target=" + target])
            }
            process.arguments.append(contentsOf: [
                "--output", "type=oci,name=" + request.image.canonicalDockerReference().rawValue +
                    ",dest=" + guestBuildRoot + "/image.tar",
            ])
        }
        try await process.start()
        let status = try await process.wait()
        guard status.exitCode == 0 else {
            throw BuildKitGuestRuntimeError.buildFailed(status.exitCode)
        }
        guard FileManager.default.fileExists(atPath: outputArchive.path) else {
            throw BuildKitGuestRuntimeError.outputMissing(outputArchive)
        }
        return try BuildKitBuildResult(image: request.image, ociArchive: outputArchive)
    }

    public func discard(_ result: BuildKitBuildResult) async throws {
        guard let workspace,
              result.ociArchive.path.hasPrefix(workspace.path + "/") else {
            throw BuildKitGuestRuntimeError.outputOutsideWorkspace(result.ociArchive)
        }
        let buildRoot = result.ociArchive.deletingLastPathComponent()
        try FileManager.default.removeItem(at: buildRoot)
    }

    private func waitForSocket(at path: URL) async throws {
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath: path.path) {
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw BuildKitGuestRuntimeError.socketDidNotBecomeReady(path)
    }

    private func nativeContainerStop(_ container: LinuxContainer) async throws {
        try await container.stop()
    }
}

public enum BuildKitGuestRuntimeError: Error, Equatable, Sendable {
    case kernelNotFound(URL)
    case alreadyRunning(BuildKitVMIdentifier)
    case notRunning(BuildKitVMIdentifier)
    case unexpectedGuest(BuildKitVMIdentifier)
    case socketDidNotBecomeReady(URL)
    case buildFailed(Int32)
    case outputMissing(URL)
    case containerWasNotCreated(String)
    case outputOutsideWorkspace(URL)
}

/// A private entitlement-free NAT allocator for the dedicated BuildKit VM.
/// It intentionally mirrors the runtime data-plane contract without touching
/// Apple's restricted vmnet APIs.
private struct BuildKitNATNetwork: Network {
    private let subnet: CIDRv4
    private let gateway: ContainerizationExtras.IPv4Address
    private var nextAddress: UInt32
    private var allocations: [String: ContainerizationExtras.IPv4Address] = [:]

    init() throws {
        // VZNATNetworkDeviceAttachment exposes Apple's fixed 192.168.64.0/24
        // NAT network. The guest address must be on that subnet or the
        // advertised gateway and DNS service are unreachable.
        subnet = try CIDRv4("192.168.64.0/24")
        gateway = try ContainerizationExtras.IPv4Address("192.168.64.1")
        nextAddress = try ContainerizationExtras.IPv4Address("192.168.64.2").value
    }

    mutating func createInterface(_ id: String) throws -> (any Interface)? {
        guard allocations[id] == nil else {
            throw BuildKitGuestRuntimeError.alreadyRunning(try BuildKitVMIdentifier(id))
        }
        let address = ContainerizationExtras.IPv4Address(nextAddress)
        guard subnet.contains(address), address != subnet.upper else {
            throw BuildKitGuestRuntimeError.socketDidNotBecomeReady(
                URL(fileURLWithPath: "/tmp/buildkit-network-address-pool")
            )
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
