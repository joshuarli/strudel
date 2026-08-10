import StrudelSystem
import Foundation

public actor HTTPServer {
    private static let inMemoryBodyLimit = 1_048_576
    private static let maximumChunkLineLength = 8_192

    private struct ParsedRequest: Sendable {
        let request: HTTPRequest
        let bodyFile: URL?
    }

    struct SocketBodyReader {
        let descriptor: Int32
        var buffered: Data
        var offset: Int = 0

        init(descriptor: Int32, buffered: Data) {
            self.descriptor = descriptor
            // A Data slice can be empty while retaining a non-zero start
            // index. The reader tracks offsets from zero, so normalize the
            // slice before using it with integer offsets.
            self.buffered = Data(buffered)
        }

        mutating func readLine() throws -> Data {
            while true {
                if let range = buffered[offset...].range(of: Data("\r\n".utf8)) {
                    let line = Data(buffered[offset..<range.lowerBound])
                    offset = range.upperBound
                    return line
                }
                try readMore()
                if buffered.count - offset > HTTPServer.maximumChunkLineLength {
                    throw HTTPParseError.invalidChunkedBody
                }
            }
        }

        mutating func readExact(_ count: Int) throws -> Data {
            guard count >= 0 else { throw HTTPParseError.invalidChunkedBody }
            while buffered.count - offset < count {
                try readMore()
            }
            let result = Data(buffered[offset..<(offset + count)])
            offset += count
            return result
        }

        var remainingData: Data {
            Data(buffered[offset...])
        }

        private mutating func readMore() throws {
            var bytes = [UInt8](repeating: 0, count: 64 * 1024)
            let count = try HTTPServer.readChunk(into: &bytes, from: descriptor)
            if offset > 0 {
                buffered.removeSubrange(..<offset)
                offset = 0
            }
            buffered.append(contentsOf: bytes.prefix(count))
        }
    }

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
                var bodyFile: URL?
                do {
                    let parsed = try Self.readRequest(from: client)
                    bodyFile = parsed.bodyFile
                    let request = parsed.request
                    connection.appendInbound(request.trailingData)
                    if let response = try await router.handle(request, on: connection) {
                        try connection.write(response.serialized())
                    }
                } catch {
                    let response = HTTPResponse.json(status: 500, value: DockerError("internal server error"))
                    try? connection.write(response.serialized())
                }
                if let bodyFile {
                    try? FileManager.default.removeItem(at: bodyFile)
                }
            }
        }
    }

    private static func readRequest(from descriptor: Int32) throws -> ParsedRequest {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let headerTerminator = Data("\r\n\r\n".utf8)
        while data.range(of: headerTerminator) == nil {
            try readMore(into: &data, buffer: &buffer, from: descriptor)
            if data.count > inMemoryBodyLimit {
                throw HTTPParseError.requestTooLarge
            }
        }

        let headerEnd = data.range(of: headerTerminator)!.upperBound
        let headerData = data[..<headerEnd]
        let headerRequest = try HTTPRequest(rawData: Data(headerData))
        if Self.isChunked(headerRequest.headers) {
            return try readChunkedRequest(
                headerData: Data(headerData),
                initialData: data[headerEnd...],
                descriptor: descriptor
            )
        }
        let contentLength = try Self.contentLength(in: headerRequest.headers)
        let requiredLength = headerEnd + contentLength

        if contentLength > inMemoryBodyLimit {
            return try spoolBody(
                headerData: Data(headerData),
                initialData: data,
                headerEnd: headerEnd,
                contentLength: contentLength,
                descriptor: descriptor
            )
        }

        while data.count < requiredLength {
            try readMore(into: &data, buffer: &buffer, from: descriptor)
            if data.count > requiredLength + buffer.count {
                throw HTTPParseError.requestTooLarge
            }
        }
        return ParsedRequest(request: try HTTPRequest(rawData: data), bodyFile: nil)
    }

    private static func readChunkedRequest(
        headerData: Data,
        initialData: Data,
        descriptor: Int32
    ) throws -> ParsedRequest {
        var reader = SocketBodyReader(descriptor: descriptor, buffered: initialData)
        var decodedBody = Data()
        var fileURL: URL?
        var fileHandle: FileHandle?
        var bodyLength = 0

        do {
            while true {
                let line = try reader.readLine()
                let sizeText = String(decoding: line, as: UTF8.self)
                    .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
                    .first
                    .map(String.init) ?? ""
                guard !sizeText.isEmpty,
                      let chunkSize = Int(sizeText, radix: 16),
                      chunkSize >= 0 else {
                    throw HTTPParseError.invalidChunkedBody
                }
                if chunkSize == 0 {
                    while true {
                        if try reader.readLine().isEmpty { break }
                    }
                    break
                }

                if fileHandle == nil && bodyLength + chunkSize > inMemoryBodyLimit {
                    let newFileURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("strudel-http-body-" + UUID().uuidString)
                    FileManager.default.createFile(atPath: newFileURL.path, contents: nil)
                    let newFileHandle = try FileHandle(forWritingTo: newFileURL)
                    try newFileHandle.write(contentsOf: decodedBody)
                    decodedBody.removeAll(keepingCapacity: false)
                    fileURL = newFileURL
                    fileHandle = newFileHandle
                }

                if let fileHandle {
                    var remaining = chunkSize
                    while remaining > 0 {
                        let piece = try reader.readExact(min(remaining, 64 * 1024))
                        try fileHandle.write(contentsOf: piece)
                        remaining -= piece.count
                    }
                } else {
                    decodedBody.append(try reader.readExact(chunkSize))
                }
                guard try reader.readExact(2) == Data("\r\n".utf8) else {
                    throw HTTPParseError.invalidChunkedBody
                }
                bodyLength += chunkSize
            }

            try fileHandle?.close()
            if let fileURL {
                return ParsedRequest(
                    request: try HTTPRequest(
                        headerData: headerData,
                        bodyFile: fileURL,
                        trailingData: reader.remainingData
                    ),
                    bodyFile: fileURL
                )
            }
            return ParsedRequest(
                request: try HTTPRequest(
                    headerData: headerData,
                    body: decodedBody,
                    trailingData: reader.remainingData
                ),
                bodyFile: nil
            )
        } catch {
            try? fileHandle?.close()
            if let fileURL {
                try? FileManager.default.removeItem(at: fileURL)
            }
            throw error
        }
    }

    private static func spoolBody(
        headerData: Data,
        initialData: Data,
        headerEnd: Int,
        contentLength: Int,
        descriptor: Int32
    ) throws -> ParsedRequest {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("strudel-http-body-" + UUID().uuidString)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)

        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }

            var bodyWritten = 0
            var trailingData = Data()
            if initialData.count > headerEnd {
                let available = initialData.count - headerEnd
                let bodyCount = min(available, contentLength)
                if bodyCount > 0 {
                    try handle.write(contentsOf: initialData[headerEnd..<(headerEnd + bodyCount)])
                    bodyWritten = bodyCount
                }
                if available > bodyCount {
                    trailingData.append(initialData[(headerEnd + bodyCount)...])
                }
            }

            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while bodyWritten < contentLength {
                let count = try readChunk(into: &buffer, from: descriptor)
                let remaining = contentLength - bodyWritten
                let bodyCount = min(Int(count), remaining)
                try handle.write(contentsOf: Data(buffer.prefix(bodyCount)))
                bodyWritten += bodyCount
                if Int(count) > bodyCount {
                    trailingData.append(contentsOf: buffer[bodyCount..<Int(count)])
                }
            }

            return ParsedRequest(
                request: try HTTPRequest(
                    headerData: headerData,
                    bodyFile: fileURL,
                    trailingData: trailingData
                ),
                bodyFile: fileURL
            )
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
    }

    private static func readMore(
        into data: inout Data,
        buffer: inout [UInt8],
        from descriptor: Int32
    ) throws {
            let count = try readChunk(into: &buffer, from: descriptor)
            data.append(contentsOf: buffer.prefix(Int(count)))
    }

    private static func readChunk(
        into buffer: inout [UInt8],
        from descriptor: Int32
    ) throws -> Int {
            let count = unsafe buffer.withUnsafeMutableBytes { bytes in
                unsafe strudel_socket_read(descriptor, bytes.baseAddress, bytes.count)
            }
            if count == 0 {
                throw HTTPParseError.incompleteBody
            }
            guard count > 0 else {
                throw SocketError.systemCall("read", errno: strudel_socket_errno())
            }
            return count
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

    private static func isChunked(_ headers: [String: String]) -> Bool {
        headers["transfer-encoding"]?
            .split(separator: ",")
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("chunked") == .orderedSame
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
