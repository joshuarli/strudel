import EngineAPI
import Foundation

@main
struct EngineDaemon {
    static func main() async throws {
        let socketPath = commandLineSocketPath()
        if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("-h") {
            print("strudel — Docker-compatible engine for Apple Silicon macOS")
            print("Usage: strudel [--socket PATH]")
            return
        }

        let router = await EngineRoutes.makeRouter()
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
}
