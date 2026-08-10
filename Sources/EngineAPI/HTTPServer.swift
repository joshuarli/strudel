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
            let router = router
            // `accept` and socket reads are blocking POSIX calls. A detached
            // task is required here: an actor-inherited task would be starved
            // by this actor immediately blocking in the next `accept`, which
            // deadlocks Docker's attach-then-start request sequence.
            Task.detached {
                defer { _ = strudel_socket_close(client) }
                let connection = HTTPConnection(descriptor: client)
                do {
                    let requestData = try Self.readRequest(from: client)
                    let request = try HTTPRequest(rawData: requestData)
                    connection.appendInbound(request.trailingData)
                    if let response = try await router.handle(request, on: connection) {
                        try connection.write(response.serialized())
                    }
                } catch {
                    let response = HTTPResponse.json(status: 500, value: DockerError("internal server error"))
                    try? connection.write(response.serialized())
                }
            }
        }
    }

    private static func readRequest(from descriptor: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let headerTerminator = Data("\r\n\r\n".utf8)
        while data.range(of: headerTerminator) == nil {
            try readMore(into: &data, buffer: &buffer, from: descriptor)
            if data.count > 1_048_576 {
                throw HTTPParseError.requestTooLarge
            }
        }

        let headerEnd = data.range(of: headerTerminator)!.upperBound
        let headerData = data[..<headerEnd]
        let headerRequest = try HTTPRequest(rawData: Data(headerData))
        let contentLength = try Self.contentLength(in: headerRequest.headers)
        let requiredLength = headerEnd + contentLength
        while data.count < requiredLength {
            try readMore(into: &data, buffer: &buffer, from: descriptor)
            if data.count > 1_048_576 {
                throw HTTPParseError.requestTooLarge
            }
        }
        return data
    }

    private static func readMore(
        into data: inout Data,
        buffer: inout [UInt8],
        from descriptor: Int32
    ) throws {
            let count = unsafe buffer.withUnsafeMutableBytes { bytes in
                unsafe strudel_socket_read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count == 0 {
                throw HTTPParseError.incompleteBody
            }
            guard count > 0 else {
                throw SocketError.systemCall("read", errno: strudel_socket_errno())
            }
            data.append(contentsOf: buffer.prefix(Int(count)))
    }

    private static func contentLength(in headers: [String: String]) throws -> Int {
        guard let value = headers["content-length"] else {
            return 0
        }
        guard let contentLength = Int(value), contentLength >= 0 else {
            throw HTTPParseError.invalidContentLength
        }
        return contentLength
    }

}

/// A single accepted Unix-domain HTTP connection. It is intentionally usable by
/// only the handler that receives it; the server closes the descriptor when the
/// request or hijacked session completes.
public final class HTTPConnection: @unchecked Sendable {
    private let descriptor: Int32
    private let inputLock = NSLock()
    private var pendingInput = Data()

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    public func write(_ data: Data) throws {
        try unsafe data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = unsafe strudel_socket_write(
                    self.descriptor,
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

    /// Reads raw bytes after an endpoint has taken ownership of this
    /// connection (for example Docker attach stdin). `nil` is a clean client
    /// half-close; callers must not attempt another HTTP parse afterward.
    public func read(maximumBytes: Int = 4096) throws -> Data? {
        precondition(maximumBytes > 0)
        if let buffered = inputLock.withLock({ () -> Data? in
            guard !pendingInput.isEmpty else { return nil }
            let count = min(maximumBytes, pendingInput.count)
            let result = pendingInput.prefix(count)
            pendingInput.removeFirst(count)
            return Data(result)
        }) {
            return buffered
        }
        var buffer = [UInt8](repeating: 0, count: maximumBytes)
        let count = unsafe buffer.withUnsafeMutableBytes { bytes in
            unsafe strudel_socket_read(descriptor, bytes.baseAddress, bytes.count)
        }
        if count == 0 {
            return nil
        }
        guard count > 0 else {
            throw SocketError.systemCall("read", errno: strudel_socket_errno())
        }
        return Data(buffer.prefix(Int(count)))
    }

    func appendInbound(_ data: Data) {
        guard !data.isEmpty else { return }
        inputLock.withLock { pendingInput.append(data) }
    }
}

public enum SocketError: Error, Equatable, Sendable {
    case systemCall(String, errno: Int32)
}
