import EngineAPI
import Engine
import EngineModel
import Build
import Images
import Runtime
import SmolVMSDK
import State
import Volumes
import Darwin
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
            print("strudel — Docker-compatible engine for Apple Silicon macOS")
            print("Usage: strudel [--socket PATH] --smolvm-library PATH --smolvm-libs PATH --smolvm-agent-rootfs PATH --smolvm-boot-helper PATH [--state-dir PATH]")
            print("       strudel spike --smolvm-library PATH --smolvm-libs PATH --smolvm-agent-rootfs PATH --smolvm-boot-helper PATH [--state-dir PATH]")
            return
        }

        let router = await EngineRoutes.makeRouter()
        let arguments = Array(CommandLine.arguments.dropFirst())
        let stateRoot = optionValue(named: "--state-dir", in: arguments).map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/strudel", isDirectory: true)
        let nativeRuntime = try SmolVMRuntime(configuration: try smolVMConfiguration(
            arguments: arguments,
            stateRoot: stateRoot
        ))
        let runtime = SmolRuntime(bridge: SmolVMEmbeddedBridge(runtime: nativeRuntime))
        let images = EngineImageStore(
            stateRoot: stateRoot.appendingPathComponent("images", isDirectory: true),
            nativeRuntime: nativeRuntime
        )
        let stateStore = StateStore(rootURL: stateRoot)
        let volumes = VolumeManager(rootURL: stateRoot.appendingPathComponent("volumes", isDirectory: true))
        let buildKitStateRoot = stateRoot.appendingPathComponent("buildkit", isDirectory: true)
        let buildKitSocket = try BuildKitSocketPath(
            path: buildKitStateRoot.appendingPathComponent("public.sock").path
        )
        let buildKitStateDirectory = try BuildKitStateDirectory(directory: buildKitStateRoot)
        let buildKitConfiguration: BuildKitConfiguration
        if let persisted = try? await stateStore.loadBuildKitConfiguration() {
            buildKitConfiguration = persisted
        } else {
            buildKitConfiguration = BuildKitConfiguration(
                identifier: try BuildKitVMIdentifier("strudel-buildkit"),
                publicSocket: buildKitSocket,
                stateDirectory: buildKitStateDirectory
            )
        }
        try await stateStore.saveBuildKitConfiguration(buildKitConfiguration)
        try FileManager.default.createDirectory(
            at: buildKitConfiguration.publicSocket.url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let buildKit = try BuildKitManager(
            configuration: buildKitConfiguration,
            runtime: SmolVMBuildKitGuestRuntime(
                provider: SmolVMNativeBuildKitGuestProvider(runtime: nativeRuntime)
            ),
            bridge: UnixSocketBuildKitTransportBridge()
        )
        let engine = DockerEngine(
            images: images,
            runtime: runtime,
            volumes: volumes,
            buildKit: buildKit,
            stateStore: stateStore
        )
        try await engine.recover()
        await DockerEngineRoutes.register(on: router, engine: engine)
        let server = HTTPServer(socketPath: socketPath, router: router)
        print("strudel listening on \(socketPath.path)")
        try await server.run()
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
}

private enum RuntimeSpikeError: Error, LocalizedError {
    case missingRequiredOption(String)
    case nonZeroExit(Int32)

    var errorDescription: String? {
        switch self {
        case .missingRequiredOption(let option):
            "strudel requires \(option) PATH"
        case .nonZeroExit(let exitCode):
            "runtime spike process exited with status \(exitCode)"
        }
    }
}
