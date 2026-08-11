import EngineModel
import Images
import Runtime
import SmolVMSDK
import Darwin
import Dispatch
import Foundation

@main
struct EngineDaemon {
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("strudel: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() async throws {
        if CommandLine.arguments.dropFirst().first == "spike" {
            let arguments = Array(CommandLine.arguments.dropFirst(2))
            if arguments.contains("--help") || arguments.contains("-h") {
                print("Usage: strudel spike --smolvm-library PATH --smolvm-libs PATH --smolvm-agent-rootfs PATH --smolvm-boot-helper PATH [--state-dir PATH]")
                return
            }
            try await runRuntimeSpike(arguments: arguments)
            return
        }

        let socketPath = commandLineSocketPath()
        if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("-h") {
            print("strudel — Docker host VM for Apple Silicon macOS")
            print("Usage: strudel [--socket PATH] [--compose-root PATH] [--publish-port HOST:GUEST] --smolvm-library PATH --smolvm-libs PATH --smolvm-agent-rootfs PATH --smolvm-boot-helper PATH [--state-dir PATH]")
            print("       strudel spike --smolvm-library PATH --smolvm-libs PATH --smolvm-agent-rootfs PATH --smolvm-boot-helper PATH [--state-dir PATH]")
            return
        }

        let arguments = Array(CommandLine.arguments.dropFirst())
        let stateRoot = optionValue(named: "--state-dir", in: arguments).map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/strudel", isDirectory: true)
        let nativeRuntime = try SmolVMRuntime(configuration: try smolVMConfiguration(
            arguments: arguments,
            stateRoot: stateRoot
        ))
        let dockerHost = DockerHostVM(
            runtime: SmolVMDockerHostMachineRuntime(runtime: nativeRuntime),
            configuration: try DockerHostConfiguration(
                stateDirectory: stateRoot.appendingPathComponent("docker-host", isDirectory: true),
                socketPath: socketPath,
                composeRoot: optionValue(named: "--compose-root", in: arguments).map(URL.init(fileURLWithPath:)),
                publishedPorts: try publishedPorts(in: arguments)
            )
        )
        let endpoint = try await dockerHost.start()
        print("strudel Docker host ready at \(endpoint.path)")
        print("export DOCKER_HOST=unix://\(endpoint.path)")

        // The embedded runtime owns a persistent guest VM. Keep this process
        // alive so its native library and vsock bridge remain loaded. On a
        // normal termination, stop through the guest agent rather than letting
        // the boot helper's parent-death watcher kill the VM: the agent syncs
        // the persistent storage disk before libkrun exits.
        let termination = TerminationSignalRelay()
        await termination.wait()
        try await dockerHost.stop()
    }

    private static func commandLineSocketPath() -> URL {
        if let index = CommandLine.arguments.firstIndex(of: "--socket"),
           index + 1 < CommandLine.arguments.count {
            return URL(fileURLWithPath: CommandLine.arguments[index + 1])
        }

        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/strudel/run/docker.sock")
    }

    /// Narrow native SDK smoke test, separate from the Docker socket.
    private static func runRuntimeSpike(arguments: [String]) async throws {
        let stateRoot = optionValue(named: "--state-dir", in: arguments).map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/strudel/m0", isDirectory: true)
        let nativeRuntime = try SmolVMRuntime(configuration: try smolVMConfiguration(
            arguments: arguments,
            stateRoot: stateRoot
        ))
        let runtime = SmolRuntime(bridge: SmolVMEmbeddedBridge(runtime: nativeRuntime))
        let images = EngineImageStore(
            stateRoot: stateRoot.appendingPathComponent("images", isDirectory: true),
            nativeRuntime: nativeRuntime
        )
        let alpine = ImageReference("docker.io/library/alpine:latest")
        _ = try await images.pull(alpine)
        let result = try await runtime.run(
            RuntimeSpecification(
                containerID: ContainerID("m0-\(UUID().uuidString.lowercased())"),
                image: alpine,
                command: ["/bin/sh", "-c", "echo hello"]
            )
        )

        FileHandle.standardOutput.write(result.stdout)
        FileHandle.standardError.write(result.stderr)
        guard result.exitCode == 0 else {
            throw RuntimeSpikeError.nonZeroExit(result.exitCode)
        }
    }

    private static func option(named name: String, in arguments: [String]) throws -> String {
        guard let value = optionValue(named: name, in: arguments) else {
            throw RuntimeSpikeError.missingRequiredOption(name)
        }
        return value
    }

    private static func smolVMConfiguration(
        arguments: [String],
        stateRoot: URL
    ) throws -> SmolVMRuntimeConfiguration {
        SmolVMRuntimeConfiguration(
            nativeLibrary: URL(fileURLWithPath: try option(named: "--smolvm-library", in: arguments)),
            stateDirectory: stateRoot.appendingPathComponent("smolvm", isDirectory: true),
            libDirectory: URL(fileURLWithPath: try option(named: "--smolvm-libs", in: arguments)),
            agentRootfs: URL(fileURLWithPath: try option(named: "--smolvm-agent-rootfs", in: arguments)),
            bootHelper: URL(fileURLWithPath: try option(named: "--smolvm-boot-helper", in: arguments))
        )
    }

    private static func optionValue(named name: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else {
            return nil
        }
        return arguments[index + 1]
    }

    private static func publishedPorts(in arguments: [String]) throws -> [SmolVMPortMapping] {
        var ports: [SmolVMPortMapping] = []
        var hostPorts = Set<UInt16>()
        var index = 0
        while index < arguments.count {
            defer { index += 1 }
            guard arguments[index] == "--publish-port" else { continue }
            guard index + 1 < arguments.count else {
                throw RuntimeSpikeError.missingRequiredOption("--publish-port HOST:GUEST")
            }
            let value = arguments[index + 1]
            let components = value.split(separator: ":", omittingEmptySubsequences: false)
            guard components.count == 2,
                  let host = UInt16(components[0]), host > 0,
                  let guest = UInt16(components[1]), guest > 0,
                  hostPorts.insert(host).inserted else {
                throw RuntimeSpikeError.invalidPublishedPort(value)
            }
            ports.append(SmolVMPortMapping(host: host, guest: guest))
            index += 1
        }
        return ports
    }
}

/// Converts the normal terminal signals into one async shutdown event. Signal
/// handlers are installed only after the VM is running so the boot helper and
/// its guest retain their normal signal dispositions.
private final class TerminationSignalRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let sources: [DispatchSourceSignal]
    private var continuation: CheckedContinuation<Void, Never>?
    private var fired = false

    init() {
        let signals: [Int32] = [SIGINT, SIGTERM]
        for signalNumber in signals {
            signal(signalNumber, SIG_IGN)
        }
        self.sources = signals.map {
            DispatchSource.makeSignalSource(signal: $0, queue: .main)
        }
        for source in sources {
            source.setEventHandler { [weak self] in
                self?.finish()
            }
        }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyFired = lock.withLock { () -> Bool in
                if fired { return true }
                self.continuation = continuation
                return false
            }
            if alreadyFired {
                continuation.resume()
            } else {
                sources.forEach { $0.resume() }
            }
        }
    }

    private func finish() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !fired else { return nil }
            fired = true
            defer { self.continuation = nil }
            return self.continuation
        }
        sources.forEach { $0.cancel() }
        continuation?.resume()
    }
}

private enum RuntimeSpikeError: Error, LocalizedError {
    case missingRequiredOption(String)
    case nonZeroExit(Int32)
    case invalidPublishedPort(String)

    var errorDescription: String? {
        switch self {
        case .missingRequiredOption(let option):
            "strudel requires \(option) PATH"
        case .nonZeroExit(let exitCode):
            "runtime spike process exited with status \(exitCode)"
        case .invalidPublishedPort(let value):
            "--publish-port must be a unique non-zero HOST:GUEST pair, got \(value)"
        }
    }
}
