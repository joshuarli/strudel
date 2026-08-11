import EngineModel
import Foundation
import SmolVMSDK

/// BuildKit service and client adapter backed entirely by the native smolvm
/// SDK. The VM image runs `buildkitd`; subsequent `buildctl` commands execute
/// inside that same durable image container. No host BuildKit binary, smolvm
/// CLI, daemon, or Apple container framework is involved.
public actor SmolVMNativeBuildKitGuestProvider: SmolVMBuildKitGuestProvider {
    private static let machineSuffix = "-smolvm-v1"
    private static let guestBuildKitSocket = "/run/buildkit/buildkitd.sock"
    private static let sharedGuestDirectory = "/workspace"

    private let runtime: SmolVMRuntime
    private var activeConfiguration: BuildKitConfiguration?
    private var machine: SmolVMMachine?
    private var artifacts: [URL: BuildArtifact] = [:]

    public init(runtime: SmolVMRuntime) {
        self.runtime = runtime
    }

    public func start(configuration: BuildKitConfiguration) async throws -> BuildKitGuest {
        if let activeConfiguration {
            guard activeConfiguration.identifier == configuration.identifier else {
                throw SmolVMBuildKitProviderError.configurationChanged
            }
            return try guest(for: activeConfiguration)
        }

        try FileManager.default.createDirectory(
            at: configuration.stateDirectory.url,
            withIntermediateDirectories: true
        )
        let nativeMachine = try await openMachine(configuration: configuration)
        let wasRunning = try await Task.detached { try nativeMachine.status().running }.value
        do {
            if !wasRunning {
                try await Task.detached { try nativeMachine.start() }.value
                // smolvm keeps OCI layers inside each machine. The service
                // machine therefore must populate its own store before its
                // image-defined buildkitd workload can start.
                _ = try await Task.detached { try nativeMachine.pullImage(configuration.image.rawValue) }.value
                try await Task.detached { try nativeMachine.startImageWorkload() }.value
            }
            try await waitForReadiness(of: nativeMachine)
        } catch {
            if !wasRunning {
                try? await Task.detached { try nativeMachine.stop() }.value
            }
            throw error
        }

        machine = nativeMachine
        activeConfiguration = configuration
        return try guest(for: configuration)
    }

    public func stop(_ guest: BuildKitGuest) async throws {
        guard let configuration = activeConfiguration,
              guest.identifier == configuration.identifier,
              let machine else {
            throw SmolVMBuildKitProviderError.guestNotRunning
        }
        try await Task.detached { try machine.stop() }.value
        self.machine = nil
        activeConfiguration = nil
    }

    public func build(
        _ request: BuildKitBuildRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitBuildResult {
        let machine = try requireMachine(for: configuration)
        try request.validateContextExists()
        let artifact = try stage(request: request, in: configuration)
        do {
            let result = try await run(
                ["buildctl"] + buildArguments(for: request, artifact: artifact),
                on: machine,
                timeoutSeconds: nil
            )
            guard result.exitCode == 0 else {
                throw SmolVMBuildKitProviderError.commandFailed(
                    command: "buildctl build",
                    exitCode: result.exitCode,
                    output: result.combinedOutput
                )
            }
            guard FileManager.default.fileExists(atPath: artifact.archive.path) else {
                throw SmolVMBuildKitProviderError.outputArchiveMissing(artifact.archive.path)
            }
            let buildResult = try BuildKitBuildResult(
                image: request.image,
                imageArchive: artifact.archive
            )
            artifacts[artifact.archive] = artifact
            return buildResult
        } catch {
            try? remove(artifact)
            throw error
        }
    }

    public func discard(_ result: BuildKitBuildResult) async throws {
        guard let artifact = artifacts.removeValue(forKey: result.imageArchive) else {
            return
        }
        try remove(artifact)
    }

    public func diskUsage(
        configuration: BuildKitConfiguration
    ) async throws -> [BuildKitCacheRecord] {
        _ = try requireMachine(for: configuration)
        throw BuildKitError.cacheUnavailable(.diskUsage)
    }

    public func prune(
        _ request: BuildKitCachePruneRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitCachePruneResult {
        _ = request
        _ = try requireMachine(for: configuration)
        throw BuildKitError.cacheUnavailable(.prune)
    }

    private func openMachine(configuration: BuildKitConfiguration) async throws -> SmolVMMachine {
        let stateDirectory = configuration.stateDirectory.url
        let upstreamSocket = try upstreamSocket(for: configuration)
        let name = configuration.identifier.rawValue + Self.machineSuffix
        let specification = SmolVMMachineSpecification(
            name: name,
            image: configuration.image.rawValue,
            mounts: [
                SmolVMHostMount(
                    source: stateDirectory,
                    target: Self.sharedGuestDirectory,
                    readOnly: false
                ),
            ],
            publishedSockets: [
                SmolVMPublishedSocket(
                    direction: .expose,
                    guestPath: Self.guestBuildKitSocket,
                    hostPath: upstreamSocket.path
                ),
            ],
            resources: SmolVMResources(cpus: 2, memoryMiB: 4_096, network: true)
        )
        let runtime = runtime
        return try await Task.detached {
            try runtime.openOrCreateMachine(specification)
        }.value
    }

    private func guest(for configuration: BuildKitConfiguration) throws -> BuildKitGuest {
        BuildKitGuest(
            identifier: configuration.identifier,
            endpoint: .unixSocket(try upstreamSocket(for: configuration))
        )
    }

    private func upstreamSocket(for configuration: BuildKitConfiguration) throws -> BuildKitSocketPath {
        try BuildKitSocketPath(
            path: configuration.stateDirectory.url.appendingPathComponent("guest.sock").path
        )
    }

    private func requireMachine(for configuration: BuildKitConfiguration) throws -> SmolVMMachine {
        guard let activeConfiguration,
              activeConfiguration.identifier == configuration.identifier,
              let machine else {
            throw SmolVMBuildKitProviderError.guestNotRunning
        }
        return machine
    }

    private func waitForReadiness(of machine: SmolVMMachine) async throws {
        var mostRecent: CommandResult?
        for _ in 0..<60 {
            if let result = try? await run(
                ["buildctl", "--addr", "unix://" + Self.guestBuildKitSocket, "debug", "workers"],
                on: machine,
                timeoutSeconds: 5
            ) {
                if result.exitCode == 0 {
                    return
                }
                mostRecent = result
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw SmolVMBuildKitProviderError.notReady(mostRecent?.combinedOutput ?? "buildkitd did not become reachable")
    }

    private func stage(
        request: BuildKitBuildRequest,
        in configuration: BuildKitConfiguration
    ) throws -> BuildArtifact {
        let identifier = UUID().uuidString.lowercased()
        let contexts = configuration.stateDirectory.url.appendingPathComponent("contexts", isDirectory: true)
        let results = configuration.stateDirectory.url.appendingPathComponent("results", isDirectory: true)
        try FileManager.default.createDirectory(at: contexts, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: true)
        let context = contexts.appendingPathComponent(identifier, isDirectory: true)
        let archive = results.appendingPathComponent(identifier).appendingPathExtension("tar")
        try FileManager.default.copyItem(at: request.contextDirectory, to: context)
        return BuildArtifact(
            identifier: identifier,
            context: context,
            archive: archive
        )
    }

    private func remove(_ artifact: BuildArtifact) throws {
        try? FileManager.default.removeItem(at: artifact.context)
        try? FileManager.default.removeItem(at: artifact.archive)
    }

    private func buildArguments(
        for request: BuildKitBuildRequest,
        artifact: BuildArtifact
    ) -> [String] {
        let guestContext = Self.sharedGuestDirectory + "/contexts/" + artifact.identifier
        let guestArchive = Self.sharedGuestDirectory + "/results/" + artifact.identifier + ".tar"
        var arguments = [
            "--addr", "unix://" + Self.guestBuildKitSocket,
            "build",
            "--frontend", "dockerfile.v0",
            "--local", "context=" + guestContext,
            "--local", "dockerfile=" + guestContext,
            "--opt", "filename=" + request.dockerfile.rawValue,
            "--output", "type=docker,dest=" + guestArchive + ",name=" + request.image.canonicalDockerReference().rawValue,
        ]
        if let target = request.target {
            arguments += ["--opt", "target=" + target]
        }
        if request.noCache {
            arguments.append("--no-cache")
        }
        for (key, value) in request.buildArguments.sorted(by: { $0.key < $1.key }) {
            arguments += ["--opt", "build-arg:" + key + "=" + value]
        }
        for cache in request.cacheImports {
            arguments += ["--import-cache", cache]
        }
        for cache in request.cacheExports {
            arguments += ["--export-cache", cache]
        }
        return arguments
    }

    private func run(
        _ command: [String],
        on machine: SmolVMMachine,
        timeoutSeconds: UInt64?
    ) async throws -> CommandResult {
        let execution = machine.prepareExecution(
            SmolVMExecutionSpecification(command: command, timeoutSeconds: timeoutSeconds)
        )
        try execution.start()
        let output = try execution.output()
        async let exitCode = execution.wait()
        var stdout = Data()
        var stderr = Data()
        for try await event in output {
            switch event {
            case .stdout(let data): stdout.append(data)
            case .stderr(let data): stderr.append(data)
            }
        }
        return CommandResult(exitCode: try await exitCode, stdout: stdout, stderr: stderr)
    }
}

private struct BuildArtifact: Sendable {
    let identifier: String
    let context: URL
    let archive: URL
}

private struct CommandResult: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data

    var combinedOutput: String {
        String(decoding: stdout + stderr, as: UTF8.self)
    }
}

public enum SmolVMBuildKitProviderError: Error, Equatable, Sendable, LocalizedError {
    case configurationChanged
    case guestNotRunning
    case notReady(String)
    case outputArchiveMissing(String)
    case commandFailed(command: String, exitCode: Int32, output: String)

    public var errorDescription: String? {
        switch self {
        case .configurationChanged:
            "the active smolvm BuildKit guest uses a different configuration"
        case .guestNotRunning:
            "the smolvm BuildKit guest is not running"
        case .notReady(let output):
            "smolvm BuildKit guest did not become ready: " + output
        case .outputArchiveMissing(let path):
            "smolvm BuildKit did not write its image archive at " + path
        case .commandFailed(let command, let exitCode, let output):
            command + " exited with status " + String(exitCode) + ": " + output
        }
    }
}
