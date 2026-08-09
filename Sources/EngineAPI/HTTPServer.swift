import StrudelSystem
import Foundation

public actor HTTPServer {
    public let socketPath: URL
    private let router: Router

    public init(socketPath: URL, router: Router) {
        self.socketPath = socketPath
        self.router = router
    }

    public func run() async throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: socketPath.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let listener = unsafe socketPath.path.withCString {
            unsafe strudel_unix_socket_listen($0, 0o600)
        }
        guard listener >= 0 else {
            throw SocketError.systemCall("listen", errno: strudel_socket_errno())
        }
        defer {
            _ = strudel_socket_close(listener)
            try? fileManager.removeItem(at: socketPath)
        }

        while true {
            let client = strudel_unix_socket_accept(listener)
            guard client >= 0 else {
                throw SocketError.systemCall("accept", errno: strudel_socket_errno())
            }
            defer { _ = strudel_socket_close(client) }

            let requestData = try readRequest(from: client)
            let request = try HTTPRequest(rawData: requestData)
            let response = await router.respond(to: request)
            try write(response.serialized(), to: client)
        }
    }

    private func readRequest(from descriptor: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let headerTerminator = Data("\r\n\r\n".utf8)
        while data.range(of: headerTerminator) == nil {
            let count = unsafe buffer.withUnsafeMutableBytes { bytes in
                unsafe strudel_socket_read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count == 0 { break }
            guard count > 0 else {
                throw SocketError.systemCall("read", errno: strudel_socket_errno())
            }
            data.append(contentsOf: buffer.prefix(Int(count)))
            if data.count > 1_048_576 {
                throw HTTPParseError.malformed
            }
        }
        return data
    }

    private func write(_ data: Data, to descriptor: Int32) throws {
        try unsafe data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = unsafe strudel_socket_write(
                    descriptor,
                    bytes.baseAddress?.advanced(by: offset),
                    bytes.count - offset
                )
                guard count > 0 else {
                    throw SocketError.systemCall("write", errno: strudel_socket_errno())
                }
                offset += Int(count)
            }
        }
    }
}

public enum SocketError: Error, Equatable, Sendable {
    case systemCall(String, errno: Int32)
}
