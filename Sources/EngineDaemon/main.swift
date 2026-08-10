import EngineAPI
import Engine
import EngineModel
import Images
import Runtime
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
                print("Usage: strudel spike --kernel PATH [--state-dir PATH]")
                return
            }
            try await runRuntimeSpike(arguments: arguments)
            return
        }

        let socketPath = commandLineSocketPath()
        if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("-h") {
            print("strudel — Docker-compatible engine for Apple Silicon macOS")
            print("Usage: strudel [--socket PATH] [--kernel PATH] [--state-dir PATH]")
            print("       strudel spike --kernel PATH [--state-dir PATH]")
            return
        }

        let router = await EngineRoutes.makeRouter()
        if let kernelPath = optionValue(named: "--kernel", in: Array(CommandLine.arguments.dropFirst())) {
            let stateRoot = optionValue(named: "--state-dir", in: Array(CommandLine.arguments.dropFirst())).map(URL.init(fileURLWithPath:))
                ?? FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support/strudel", isDirectory: true)
            let runtime = try await AppleRuntime(
                kernelURL: URL(fileURLWithPath: kernelPath),
                stateRoot: stateRoot
            )
            let images = EngineImageStore(nativeStore: await runtime.imageStore())
            let stateStore = StateStore(rootURL: stateRoot)
            let volumes = VolumeManager(rootURL: stateRoot.appendingPathComponent("volumes", isDirectory: true))
            let engine = DockerEngine(images: images, runtime: runtime, volumes: volumes, stateStore: stateStore)
            try await engine.recover()
            await DockerEngineRoutes.register(on: router, engine: engine)
        }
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

    /// M0's intentionally narrow, direct Containerization lifecycle proof.
    /// This command is separate from the Engine socket because M0 establishes
    /// the native runtime contract before it is exposed as Docker API behavior.
    private static func runRuntimeSpike(arguments: [String]) async throws {
        let kernelPath = try option(named: "--kernel", in: arguments)
        let stateRoot = optionValue(named: "--state-dir", in: arguments).map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/strudel/m0", isDirectory: true)

        let runtime = try await AppleRuntime(
            kernelURL: URL(fileURLWithPath: kernelPath),
            stateRoot: stateRoot
        )
        let alpine = ImageReference("docker.io/library/alpine:latest")
        _ = try await runtime.pull(alpine)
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
            "strudel spike requires \(option) PATH"
        case .nonZeroExit(let exitCode):
            "runtime spike process exited with status \(exitCode)"
        }
    }
}
