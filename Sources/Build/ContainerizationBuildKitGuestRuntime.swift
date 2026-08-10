import Containerization
import ContainerizationEXT4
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
    private static let cacheFilesystemSizeInBytes: UInt64 = 8 * 1_024 * 1_024 * 1_024
    private static let cacheFilesystemJournalSizeInBytes: UInt64 = 64 * 1_024 * 1_024
    private static let cacheFilesystemVersion = "4\n"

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
        let cacheFilesystem = stateRoot.appendingPathComponent("cache.ext4", isDirectory: false)
        try fileManager.createDirectory(at: managerRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        try prepareCacheFilesystem(at: cacheFilesystem)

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
        let nativeContainerRoot = managerRoot
            .appendingPathComponent("containers", isDirectory: true)
            .appendingPathComponent(nativeID, isDirectory: true)
        // Older experimental builds retained this directory in order to put
        // the cache in the rootfs. The supported layout uses a dedicated
        // cache disk, so remove only this owned stale container directory
        // before ContainerManager creates a fresh BuildKit guest.
        if fileManager.fileExists(atPath: nativeContainerRoot.path) {
            try fileManager.removeItem(at: nativeContainerRoot)
        }
        var nativeContainer: LinuxContainer?
        let startupOutput = BuildKitOutputWriter()

        do {
            let configure: (inout LinuxContainer.Configuration) throws -> Void = { process in
                process.cpus = 2
                process.memoryInBytes = 4 * 1_024 * 1_024 * 1_024
                process.process.arguments = [
                    "/usr/bin/rootlesskit",
                    "/usr/bin/buildkitd",
                    "--addr", "unix://" + Self.guestSocketPath,
                    "--root", Self.guestCachePath,
                    "--oci-worker-rootless",
                    // The cache filesystem is a real ext4 block device, so
                    // rootless overlayfs keeps executable layer mounts and
                    // BuildKit's cache database in Linux rather than routing
                    // metadata-heavy work through virtiofs.
                    "--oci-worker-snapshotter=overlayfs",
                    "--oci-worker-no-process-sandbox",
                ]
                process.process.stderr = startupOutput
                process.mounts.append(
                    Mount.share(
                        source: workspaceRoot.path,
                        destination: Self.guestWorkspacePath
                    )
                )
                // BuildKit performs metadata-heavy small-file I/O. Keep its
                // root on a persistent ext4 virtio-block disk so those
                // operations execute in Linux rather than through macOS
                // virtiofs. The disk is file-backed on the host and survives
                // guest/container recreation without exposing its hot path as
                // a host directory share.
                process.mounts.append(
                    Mount.block(
                        format: "ext4",
                        source: cacheFilesystem.path,
                        destination: Self.guestCachePath,
                        // BuildKit's bbolt metadata explicitly calls fsync at
                        // transaction boundaries. VZ's fsync mode preserves
                        // those durability points without synchronizing every
                        // guest write as `full` does.
                        runtimeOptions: ["vzDiskImageSynchronizationMode=fsync"]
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

            nativeContainer = try await nativeManager.create(
                nativeID,
                image: image,
                rootfsSizeInBytes: Self.rootfsSizeInBytes,
                networking: true,
                configuration: configure
            )
            guard let nativeContainer else {
                throw BuildKitGuestRuntimeError.containerWasNotCreated(nativeID)
            }
            try await nativeContainer.create()
            try await nativeContainer.start()
            do {
                try await waitForBuildKit(at: relayPath, in: nativeContainer)
            } catch {
                let message = String(data: startupOutput.data, encoding: .utf8) ?? ""
                if !message.isEmpty {
                    throw BuildKitGuestRuntimeError.buildKitProcessFailed(message)
                }
                throw error
            }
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
            for cacheImport in request.cacheImports {
                process.arguments.append(contentsOf: ["--import-cache", cacheImport])
            }
            process.arguments.append(contentsOf: [
                "--output", "type=oci,name=" + request.image.canonicalDockerReference().rawValue +
                    ",dest=" + guestBuildRoot + "/image.tar",
            ])
            for cacheExport in request.cacheExports {
                process.arguments.append(contentsOf: ["--export-cache", cacheExport])
            }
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

    public func diskUsage(
        configuration: BuildKitConfiguration
    ) async throws -> [BuildKitCacheRecord] {
        guard let container, self.configuration?.identifier == configuration.identifier else {
            throw BuildKitGuestRuntimeError.notRunning(configuration.identifier)
        }
        let result = try await runBuildctl(
            ["du", "--format=json"],
            in: container
        )
        guard result.exitCode == 0 else {
            throw BuildKitGuestRuntimeError.cacheCommandFailed(
                operation: "du",
                exitCode: result.exitCode,
                message: result.stderr
            )
        }
        guard let data = result.stdout.data(using: .utf8) else {
            throw BuildKitGuestRuntimeError.invalidCacheOutput("du output is not UTF-8")
        }
        do {
            return try JSONDecoder().decode([BuildKitCacheRecord].self, from: data)
        } catch {
            throw BuildKitGuestRuntimeError.invalidCacheOutput("unable to decode du output")
        }
    }

    public func prune(
        _ request: BuildKitCachePruneRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitCachePruneResult {
        guard let container, self.configuration?.identifier == configuration.identifier else {
            throw BuildKitGuestRuntimeError.notRunning(configuration.identifier)
        }
        var arguments = ["prune", "--format", "{{json .}}"]
        if request.all {
            arguments.append("--all")
        }
        if let keepStorageBytes = request.maxUsedSpaceBytes ?? request.keepStorageBytes {
            arguments.append(contentsOf: ["--keep-storage", String(keepStorageBytes)])
        }
        if let reservedSpaceBytes = request.reservedSpaceBytes {
            arguments.append(contentsOf: ["--keep-storage-min", String(reservedSpaceBytes)])
        }
        if let minFreeSpaceBytes = request.minFreeSpaceBytes {
            arguments.append(contentsOf: ["--free-storage", String(minFreeSpaceBytes)])
        }
        if let untilValues = request.filters["until"], !untilValues.isEmpty {
            guard untilValues.count == 1 else {
                throw BuildKitGuestRuntimeError.invalidCacheFilter(
                    "the 'until' filter expects exactly one value"
                )
            }
            arguments.append(contentsOf: [
                "--keep-duration",
                try Self.keepDurationString(from: untilValues[0]),
            ])
        }
        for (key, values) in request.filters.sorted(by: { $0.key < $1.key }) {
            guard key != "until" else { continue }
            if values.isEmpty {
                arguments.append(contentsOf: ["--filter", key])
            } else {
                for value in values.sorted() {
                    let operatorValue = key == "id" ? "~=\(value)" : "==\(value)"
                    arguments.append(contentsOf: ["--filter", "\(key)\(operatorValue)"])
                }
            }
        }

        let result = try await runBuildctl(arguments, in: container)
        guard result.exitCode == 0 else {
            throw BuildKitGuestRuntimeError.cacheCommandFailed(
                operation: "prune",
                exitCode: result.exitCode,
                message: result.stderr
            )
        }

        var deletedIDs: [String] = []
        var reclaimed: Int64 = 0
        for line in result.stdout.split(whereSeparator: \Character.isNewline) {
            guard let data = line.data(using: .utf8),
                  let item = try? JSONDecoder().decode(BuildKitPruneOutput.self, from: data) else {
                continue
            }
            if let id = item.id {
                deletedIDs.append(id)
            }
            reclaimed += item.sizeBytes ?? 0
        }
        return BuildKitCachePruneResult(
            deletedCacheIDs: deletedIDs,
            spaceReclaimedBytes: reclaimed
        )
    }

    private func runBuildctl(
        _ arguments: [String],
        in container: LinuxContainer
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let stdout = BuildKitOutputWriter()
        let stderr = BuildKitOutputWriter()
        let process = try await container.exec("buildctl-" + UUID().uuidString.lowercased()) { process in
            process.arguments = [
                "/usr/bin/buildctl",
                "--addr", "unix://" + Self.guestSocketPath,
            ] + arguments
            process.stdout = stdout
            process.stderr = stderr
        }
        try await process.start()
        let status = try await process.wait()
        try? await process.delete()
        return (
            status.exitCode,
            String(data: stdout.data, encoding: .utf8) ?? "",
            String(data: stderr.data, encoding: .utf8) ?? ""
        )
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

    private static func keepDurationString(from untilValue: String) throws -> String {
        if let duration = parseDuration(untilValue) {
            return duration
        }

        let untilDate: Date?
        if let timestamp = TimeInterval(untilValue) {
            untilDate = Date(timeIntervalSince1970: timestamp)
        } else {
            let formatter = ISO8601DateFormatter()
            let rfc3339Formatter = DateFormatter()
            rfc3339Formatter.locale = Locale(identifier: "en_US_POSIX")
            rfc3339Formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZZZZZ"
            untilDate = formatter.date(from: untilValue)
                ?? rfc3339Formatter.date(from: untilValue)
        }
        guard let untilDate else {
            throw BuildKitGuestRuntimeError.invalidCacheFilter(
                "invalid 'until' value: " + untilValue
            )
        }
        let seconds = max(0, Int(Date().timeIntervalSince(untilDate)))
        return String(seconds) + "s"
    }

    private static func parseDuration(_ value: String) -> String? {
        let original = value
        var remaining = value
        var totalSeconds: Double = 0
        var sawUnit = false
        let units: [(suffix: Character, multiplier: Double)] = [
            ("d", 86_400),
            ("h", 3_600),
            ("m", 60),
            ("s", 1),
        ]

        while !remaining.isEmpty {
            guard let unit = units.first(where: { remaining.contains($0.suffix) }),
                  let range = remaining.range(of: String(unit.suffix)) else {
                return nil
            }
            let number = String(remaining[..<range.lowerBound])
            guard let value = Double(number), value >= 0 else { return nil }
            totalSeconds += value * unit.multiplier
            sawUnit = true
            remaining.removeSubrange(...range.lowerBound)
        }
        guard sawUnit, totalSeconds >= 0 else { return nil }
        return original
    }

    private func waitForBuildKit(
        at relayPath: URL,
        in container: LinuxContainer
    ) async throws {
        try await waitForSocket(at: relayPath)
        var lastFailure = "BuildKit did not answer a health check"
        for _ in 0..<300 {
            let health = try await runBuildctl(["debug", "workers"], in: container)
            if health.exitCode == 0 {
                return
            }
            let message = health.stderr.isEmpty ? health.stdout : health.stderr
            if !message.isEmpty {
                lastFailure = message
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw BuildKitGuestRuntimeError.buildKitProcessFailed(lastFailure)
    }

    private func prepareCacheFilesystem(at path: URL) throws {
        let versionPath = path.appendingPathExtension("version")
        let fileManager = FileManager.default
        let isCurrent = fileManager.fileExists(atPath: path.path)
            && (try? String(contentsOf: versionPath, encoding: .utf8)) == Self.cacheFilesystemVersion
        guard !isCurrent else {
            return
        }
        if fileManager.fileExists(atPath: path.path) {
            try fileManager.removeItem(at: path)
        }
        let formatter = try EXT4.Formatter(
            FilePath(path.path),
            minDiskSize: Self.cacheFilesystemSizeInBytes,
            journal: EXT4.JournalConfig(
                size: Self.cacheFilesystemJournalSizeInBytes,
                defaultMode: .ordered
            )
        )
        try formatter.create(
            path: FilePath("/"),
            mode: EXT4.Inode.Mode(.S_IFDIR, 0o755),
            uid: 1000,
            gid: 1000,
            recursion: false
        )
        try formatter.close()
        try Data(Self.cacheFilesystemVersion.utf8).write(to: versionPath, options: .atomic)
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
    case cacheCommandFailed(operation: String, exitCode: Int32, message: String)
    case invalidCacheFilter(String)
    case invalidCacheOutput(String)
    case buildKitProcessFailed(String)
    case outputMissing(URL)
    case containerWasNotCreated(String)
    case outputOutsideWorkspace(URL)
}

private final class BuildKitOutputWriter: Writer, @unchecked Sendable {
    nonisolated(unsafe) var data = Data()

    func write(_ data: Data) throws {
        self.data.append(data)
    }

    func close() throws {}
}

private struct BuildKitPruneOutput: Decodable {
    let id: String?
    let sizeBytes: Int64?

    enum CodingKeys: String, CodingKey {
        case id
        case sizeBytes = "size"
        case legacyID = "ID"
        case legacySize = "Size"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(String.self, forKey: .id)
            ?? values.decodeIfPresent(String.self, forKey: .legacyID)
        sizeBytes = try values.decodeIfPresent(Int64.self, forKey: .sizeBytes)
            ?? values.decodeIfPresent(Int64.self, forKey: .legacySize)
    }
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
