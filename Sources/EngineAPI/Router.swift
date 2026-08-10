import EngineModel
import Foundation

public enum HTTPMethod: String, Codable, Sendable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case delete = "DELETE"
    case head = "HEAD"
}

/// A query item preserves Docker's distinction between a missing value and an
/// explicitly empty value. Route handlers decode these into endpoint-specific
/// request types rather than using an untyped dictionary.
public struct HTTPQueryItem: Sendable, Equatable {
    public let name: String
    public let value: String?

    public init(name: String, value: String?) {
        self.name = name
        self.value = value
    }
}

public struct HTTPRequest: Sendable, Equatable {
    public let method: HTTPMethod
    public let path: String
    public let headers: [String: String]
    public let body: Data
    /// A large request body may be spooled by `HTTPServer` instead of being
    /// copied into memory. The file is owned by the request handler's
    /// lifetime and is removed by the server after routing completes.
    public let bodyFile: URL?
    /// Bytes read from the socket after this request's declared body. These
    /// belong to a hijacked stream, not the HTTP request itself.
    public let trailingData: Data
    public let queryItems: [HTTPQueryItem]
    public let pathParameters: [String: String]

    public init(
        method: HTTPMethod,
        path: String,
        headers: [String: String] = [:],
        body: Data = Data(),
        bodyFile: URL? = nil
    ) {
        let target = Self.parseTarget(path)
        self.method = method
        self.path = target.path
        self.headers = headers
        self.body = body
        self.bodyFile = bodyFile
        self.trailingData = Data()
        self.queryItems = target.queryItems
        self.pathParameters = [:]
    }

    public init(rawData: Data) throws {
        let header = try Self.parseHeader(in: rawData)
        let bodyOffset = header.headerEnd
        let declaredLength = Int(header.headers["content-length"] ?? "0") ?? 0
        let bodyEnd = min(rawData.count, bodyOffset + declaredLength)
        let body = bodyOffset <= rawData.count ? Data(rawData[bodyOffset..<bodyEnd]) : Data()
        let trailingData = bodyEnd < rawData.count ? Data(rawData[bodyEnd...]) : Data()
        self.init(
            method: header.method,
            path: header.target.path,
            headers: header.headers,
            body: body,
            bodyFile: nil,
            queryItems: header.target.queryItems,
            pathParameters: [:],
            trailingData: trailingData
        )
    }

    /// Parses only the request line and headers from an accumulated socket
    /// buffer. The buffer may already contain body bytes; parsing stops at the
    /// header terminator so the server does not need to copy the header slice.
    init(headerOnlyData: Data) throws {
        let header = try Self.parseHeader(in: headerOnlyData)
        self.init(
            method: header.method,
            path: header.target.path,
            headers: header.headers,
            body: Data(),
            bodyFile: nil,
            queryItems: header.target.queryItems,
            pathParameters: [:],
            trailingData: Data()
        )
    }

    private init(
        method: HTTPMethod,
        path: String,
        headers: [String: String],
        body: Data,
        bodyFile: URL? = nil,
        queryItems: [HTTPQueryItem],
        pathParameters: [String: String],
        trailingData: Data = Data()
    ) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
        self.bodyFile = bodyFile
        self.trailingData = trailingData
        self.queryItems = queryItems
        self.pathParameters = pathParameters
    }

    func binding(pathParameters: [String: String]) -> HTTPRequest {
        HTTPRequest(
            method: method,
            path: path,
            headers: headers,
            body: body,
            bodyFile: bodyFile,
            queryItems: queryItems,
            pathParameters: pathParameters,
            trailingData: trailingData
        )
    }

    /// Reuses the already-parsed request line and headers when the socket
    /// reader finishes collecting the declared body. This avoids reparsing a
    /// Docker request twice (once to discover its headers and again to attach
    /// the body) on the normal in-memory path.
    func replacing(body: Data, bodyFile: URL?, trailingData: Data) -> HTTPRequest {
        HTTPRequest(
            method: method,
            path: path,
            headers: headers,
            body: body,
            bodyFile: bodyFile,
            queryItems: queryItems,
            pathParameters: pathParameters,
            trailingData: trailingData
        )
    }

    /// Internal construction used after `HTTPServer` has parsed a request
    /// header and spooled its declared body to disk.
    init(headerData: Data, bodyFile: URL, trailingData: Data = Data()) throws {
        try self.init(headerData: headerData, body: Data(), bodyFile: bodyFile, trailingData: trailingData)
    }

    /// Internal construction used by the HTTP parser for decoded transfer
    /// encodings whose body is still below the in-memory threshold.
    init(headerData: Data, body: Data, trailingData: Data = Data()) throws {
        try self.init(headerData: headerData, body: body, bodyFile: nil, trailingData: trailingData)
    }

    private init(headerData: Data, body: Data, bodyFile: URL?, trailingData: Data) throws {
        let header = try Self.parseHeader(in: headerData)
        self.init(
            method: header.method,
            path: header.target.path,
            headers: header.headers,
            body: body,
            bodyFile: bodyFile,
            queryItems: header.target.queryItems,
            pathParameters: [:],
            trailingData: trailingData
        )
    }

    private static func parseTarget(_ target: String) -> (path: String, queryItems: [HTTPQueryItem]) {
        // Docker uses origin-form request targets. Avoid URLComponents for the
        // overwhelmingly common path-only case; it reparses the complete URL
        // and allocates intermediate strings for every Engine call.
        guard let questionMark = target.firstIndex(of: "?") else {
            return (target, [])
        }
        let path = String(target[..<questionMark])
        let query = target[target.index(after: questionMark)...]
        guard !query.isEmpty else { return (path, []) }

        var queryItems: [HTTPQueryItem] = []
        queryItems.reserveCapacity(query.reduce(into: 1) { count, character in
            if character == "&" { count += 1 }
        })
        for item in query.split(separator: "&", omittingEmptySubsequences: false) {
            guard !item.isEmpty else { continue }
            if let equals = item.firstIndex(of: "=") {
                let rawName = String(item[..<equals])
                let rawValue = String(item[item.index(after: equals)...])
                queryItems.append(
                    HTTPQueryItem(
                        name: rawName.removingPercentEncoding ?? rawName,
                        value: rawValue.removingPercentEncoding ?? rawValue
                    )
                )
            } else {
                let rawName = String(item)
                queryItems.append(
                    HTTPQueryItem(name: rawName.removingPercentEncoding ?? rawName, value: nil)
                )
            }
        }
        return (path, queryItems)
    }

    private struct ParsedHeader {
        let method: HTTPMethod
        let target: (path: String, queryItems: [HTTPQueryItem])
        let headers: [String: String]
        let headerEnd: Int
    }

    private static func parseHeader(in data: Data) throws -> ParsedHeader {
        guard let terminator = headerTerminator(in: data),
              let requestLineEnd = lineEnd(in: data, from: 0, before: terminator + 2) else {
            throw HTTPParseError.malformed
        }

        var cursor = 0
        guard let methodRange = nextToken(in: data, cursor: &cursor, before: requestLineEnd),
              let targetRange = nextToken(in: data, cursor: &cursor, before: requestLineEnd),
              let versionRange = nextToken(in: data, cursor: &cursor, before: requestLineEnd),
              cursor == requestLineEnd,
              let method = method(in: data, range: methodRange),
              isASCII(in: data, range: versionRange),
              let rawTarget = String(bytes: data[targetRange], encoding: .utf8) else {
            throw HTTPParseError.malformed
        }

        var headers: [String: String] = [:]
        // Docker requests normally carry only a handful of headers. Reserving
        // eight entries forces a dictionary allocation even for the common
        // one- or two-header probe requests.
        headers.reserveCapacity(4)
        cursor = requestLineEnd + 2
        while cursor < terminator {
            guard let end = lineEnd(in: data, from: cursor, before: terminator + 2) else {
                throw HTTPParseError.malformed
            }
            guard let colon = data[cursor..<end].firstIndex(of: 58) else {
                throw HTTPParseError.malformed
            }
            let valueStart = trimmedStart(in: data, from: colon + 1, before: end)
            guard let name = String(bytes: data[cursor..<colon], encoding: .utf8)?.lowercased(),
                  let value = String(bytes: data[valueStart..<end], encoding: .utf8) else {
                throw HTTPParseError.invalidEncoding
            }
            headers[name] = value
            cursor = end + 2
        }

        return ParsedHeader(
            method: method,
            target: parseTarget(rawTarget),
            headers: headers,
            headerEnd: terminator + 4
        )
    }

    private static func headerTerminator(in data: Data) -> Int? {
        guard data.count >= 4 else { return nil }
        var index = 0
        while index <= data.count - 4 {
            if data[index] == 13, data[index + 1] == 10,
               data[index + 2] == 13, data[index + 3] == 10 {
                return index
            }
            index += 1
        }
        return nil
    }

    private static func lineEnd(in data: Data, from start: Int, before end: Int) -> Int? {
        guard start <= end else { return nil }
        var index = start
        while index + 1 < end {
            if data[index] == 13, data[index + 1] == 10 { return index }
            index += 1
        }
        return nil
    }

    private static func nextToken(in data: Data, cursor: inout Int, before end: Int) -> Range<Int>? {
        while cursor < end, data[cursor] == 32 { cursor += 1 }
        let start = cursor
        while cursor < end, data[cursor] != 32 { cursor += 1 }
        return start < cursor ? start..<cursor : nil
    }

    private static func trimmedStart(in data: Data, from start: Int, before end: Int) -> Int {
        var index = start
        while index < end, data[index] == 32 || data[index] == 9 { index += 1 }
        return index
    }

    private static func method(in data: Data, range: Range<Int>) -> HTTPMethod? {
        switch range.count {
        case 3 where data[range.lowerBound] == 71
                    && data[range.lowerBound + 1] == 69
                    && data[range.lowerBound + 2] == 84:
            return .get
        case 4 where data[range.lowerBound] == 80
                    && data[range.lowerBound + 1] == 79
                    && data[range.lowerBound + 2] == 83
                    && data[range.lowerBound + 3] == 84:
            return .post
        case 3 where data[range.lowerBound] == 80
                    && data[range.lowerBound + 1] == 85
                    && data[range.lowerBound + 2] == 84:
            return .put
        case 6 where data[range.lowerBound] == 68
                    && data[range.lowerBound + 1] == 69
                    && data[range.lowerBound + 2] == 76
                    && data[range.lowerBound + 3] == 69
                    && data[range.lowerBound + 4] == 84
                    && data[range.lowerBound + 5] == 69:
            return .delete
        case 4 where data[range.lowerBound] == 72
                    && data[range.lowerBound + 1] == 69
                    && data[range.lowerBound + 2] == 65
                    && data[range.lowerBound + 3] == 68:
            return .head
        default:
            return nil
        }
    }

    private static func isASCII(in data: Data, range: Range<Int>) -> Bool {
        for index in range where data[index] >= 128 {
            return false
        }
        return !range.isEmpty
    }
}

public struct HTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data
    private let serializedBytes: Data?

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.serializedBytes = nil
    }

    private init(
        statusCode: Int,
        headers: [String: String],
        body: Data,
        serializedBytes: Data
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.serializedBytes = serializedBytes
    }

    /// Static Engine responses are returned for many Docker probes. Cache
    /// their complete wire representation once; dynamic responses continue to
    /// pay only for the serialization they actually need.
    func cachingSerialization() -> HTTPResponse {
        let response = HTTPResponse(statusCode: statusCode, headers: headers, body: body)
        return HTTPResponse(
            statusCode: statusCode,
            headers: headers,
            body: body,
            serializedBytes: response.serialize()
        )
    }

    public static func text(
        status: Int = 200,
        _ value: String,
        headers: [String: String] = [:]
    ) -> HTTPResponse {
        var headers = headers
        headers["Content-Type"] = "text/plain; charset=utf-8"
        return HTTPResponse(
            statusCode: status,
            headers: headers,
            body: Data(value.utf8)
        )
    }

    public static func json<Value: Encodable>(status: Int = 200, value: Value) -> HTTPResponse {
        let body = (try? JSONEncoder().encode(value)) ?? Data()
        return HTTPResponse(
            statusCode: status,
            headers: ["Content-Type": "application/json"],
            body: body
        )
    }

    public func serialized() -> Data {
        serializedBytes ?? serialize()
    }

    private func serialize() -> Data {
        let reason = Self.reasonPhrase(for: statusCode)
        var result = Data()
        result.reserveCapacity(
            64 + body.count + headers.reduce(0) {
                $0 + $1.key.utf8.count + $1.value.utf8.count + 4
            }
        )
        result.append(contentsOf: "HTTP/1.1 \(statusCode) \(reason)\r\n".utf8)

        // Docker's normal JSON and empty lifecycle responses are the common
        // case. Avoid copying the header dictionary and allocating a Data
        // value for every header line on those paths.
        if headers.count == 1, headers["Content-Type"] == "application/json" {
            result.append(contentsOf: "Content-Type: application/json\r\n".utf8)
            result.append(contentsOf: "Content-Length: ".utf8)
            result.append(contentsOf: String(body.count).utf8)
            result.append(contentsOf: "\r\nConnection: close\r\n".utf8)
        } else if headers.isEmpty {
            result.append(contentsOf: "Content-Length: ".utf8)
            result.append(contentsOf: String(body.count).utf8)
            result.append(contentsOf: "\r\nConnection: close\r\n".utf8)
        } else {
            var allHeaders = headers
            allHeaders["Content-Length"] = String(body.count)
            allHeaders["Connection"] = "close"
            for (name, value) in allHeaders.sorted(by: { $0.key < $1.key }) {
                result.append(contentsOf: name.utf8)
                result.append(contentsOf: ": ".utf8)
                result.append(contentsOf: value.utf8)
                result.append(contentsOf: "\r\n".utf8)
            }
        }
        result.append(contentsOf: "\r\n".utf8)
        result.append(body)
        return result
    }

    public static func == (lhs: HTTPResponse, rhs: HTTPResponse) -> Bool {
        lhs.statusCode == rhs.statusCode && lhs.headers == rhs.headers && lhs.body == rhs.body
    }

    private static func reasonPhrase(for statusCode: Int) -> String {
        switch statusCode {
        case 200: "OK"
        case 201: "Created"
        case 204: "No Content"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 409: "Conflict"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 505: "HTTP Version Not Supported"
        default: ""
        }
    }
}

public enum HTTPParseError: Error, Equatable, Sendable {
    case invalidEncoding
    case malformed
    case invalidContentLength
    case invalidChunkedBody
    case incompleteBody
    case requestTooLarge
}

public actor Router {
    public typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse
    public typealias HijackHandler = @Sendable (HTTPRequest, HTTPConnection) async throws -> Void
    /// A connection handler may either return a conventional response or take
    /// ownership of the connection after writing an upgraded/streaming header.
    public typealias ConnectionHandler = @Sendable (HTTPRequest, HTTPConnection) async -> HTTPResponse?

    private var routes: [Route] = []

    public init() {}

    public func register(method: HTTPMethod, path: String, handler: @escaping Handler) {
        routes.removeAll { $0.method == method && $0.pattern.rawValue == path }
        routes.append(Route(method: method, pattern: RoutePattern(path), action: .response(handler)))
    }

    /// Registers a route that takes ownership of a single HTTP connection after
    /// parsing. Docker uses this for attach/exec; the connection is no longer a
    /// normal request-response exchange once the handler writes its upgrade.
    public func registerHijack(method: HTTPMethod, path: String, handler: @escaping HijackHandler) {
        routes.removeAll { $0.method == method && $0.pattern.rawValue == path }
        routes.append(Route(method: method, pattern: RoutePattern(path), action: .hijack(handler)))
    }

    /// Registers an endpoint that can acknowledge a request before its body is
    /// available. Docker's `/wait` contract relies on this: clients wait for
    /// the response headers before sending `/start`.
    public func registerStreaming(method: HTTPMethod, path: String, handler: @escaping ConnectionHandler) {
        routes.removeAll { $0.method == method && $0.pattern.rawValue == path }
        routes.append(Route(method: method, pattern: RoutePattern(path), action: .streaming(handler)))
    }

    public func respond(to request: HTTPRequest) async -> HTTPResponse {
        do {
            let path = try VersionNegotiation.routePath(for: request.path)
            let pathSegments = path.split(separator: "/", omittingEmptySubsequences: true)
            for route in routes where route.method == request.method {
                if let pathParameters = route.pattern.bind(pathSegments) {
                    switch route.action {
                    case .response(let handler):
                        let boundRequest = pathParameters.isEmpty
                            ? request
                            : request.binding(pathParameters: pathParameters)
                        return await handler(boundRequest)
                    case .hijack:
                        return .json(status: 400, value: DockerError("route requires an upgraded connection"))
                    case .streaming:
                        return .json(status: 400, value: DockerError("route requires a streaming connection"))
                    }
                }
            }
            return .json(status: 404, value: DockerError("route not found"))
        } catch let error as DockerVersionError {
            return .json(status: 400, value: DockerError(error.message))
        } catch {
            return .json(status: 500, value: DockerError("internal server error"))
        }
    }

    /// Dispatches a request from the socket server. `nil` means a hijack handler
    /// completed and has already written the full upgraded exchange.
    func handle(_ request: HTTPRequest, on connection: HTTPConnection) async throws -> HTTPResponse? {
        do {
            let path = try VersionNegotiation.routePath(for: request.path)
            let pathSegments = path.split(separator: "/", omittingEmptySubsequences: true)
            for route in routes where route.method == request.method {
                if let pathParameters = route.pattern.bind(pathSegments) {
                    let boundRequest = pathParameters.isEmpty
                        ? request
                        : request.binding(pathParameters: pathParameters)
                    switch route.action {
                    case .response(let handler):
                        return await handler(boundRequest)
                    case .hijack(let handler):
                        try await handler(boundRequest, connection)
                        return nil
                    case .streaming(let handler):
                        return await handler(boundRequest, connection)
                    }
                }
            }
            return .json(status: 404, value: DockerError("route not found"))
        } catch let error as DockerVersionError {
            return .json(status: 400, value: DockerError(error.message))
        } catch {
            return .json(status: 500, value: DockerError("internal server error"))
        }
    }

    private struct Route: Sendable {
        let method: HTTPMethod
        let pattern: RoutePattern
        let action: Action
    }

    private enum Action: Sendable {
        case response(Handler)
        case hijack(HijackHandler)
        case streaming(ConnectionHandler)
    }

    private struct RoutePattern: Sendable {
        enum Segment: Sendable, Equatable {
            case literal(String)
            case parameter(String)
            case wildcardParameter(String)
        }

        let rawValue: String
        let segments: [Segment]
        let hasParameters: Bool

        init(_ rawValue: String) {
            self.rawValue = rawValue
            let parsedSegments = rawValue.split(separator: "/", omittingEmptySubsequences: true).map { segment in
                if segment.first == "{", segment.last == "}", segment.count > 2 {
                    let name = String(segment.dropFirst().dropLast())
                    if name.hasSuffix("...") {
                        return Segment.wildcardParameter(String(name.dropLast(3)))
                    } else {
                        return Segment.parameter(name)
                    }
                } else {
                    return Segment.literal(String(segment))
                }
            }
            self.segments = parsedSegments
            self.hasParameters = parsedSegments.contains {
                if case .literal = $0 { return false }
                return true
            }
        }

        func bind(_ pathSegments: [Substring]) -> [String: String]? {
            if !hasParameters {
                guard pathSegments.count == segments.count else { return nil }
                for (segment, value) in zip(segments, pathSegments) {
                    guard case .literal(let literal) = segment, literal == value else {
                        return nil
                    }
                }
                return [:]
            }

            func match(_ patternIndex: Int, _ valueIndex: Int, _ parameters: [String: String]) -> [String: String]? {
                if patternIndex == segments.count {
                    return valueIndex == pathSegments.count ? parameters : nil
                }
                switch segments[patternIndex] {
                case .literal(let literal):
                    guard valueIndex < pathSegments.count, literal == pathSegments[valueIndex] else { return nil }
                    return match(patternIndex + 1, valueIndex + 1, parameters)
                case .parameter(let name):
                    guard valueIndex < pathSegments.count else { return nil }
                    var next = parameters
                    let value = String(pathSegments[valueIndex])
                    next[name] = value.removingPercentEncoding ?? value
                    return match(patternIndex + 1, valueIndex + 1, next)
                case .wildcardParameter(let name):
                    let remainingPattern = segments.count - patternIndex - 1
                    guard pathSegments.count - valueIndex >= remainingPattern else { return nil }
                    let maxEnd = pathSegments.count - remainingPattern
                    for end in stride(from: maxEnd, through: valueIndex, by: -1) {
                        var next = parameters
                        let value = pathSegments[valueIndex..<end].map(String.init).joined(separator: "/")
                        next[name] = value.removingPercentEncoding ?? value
                        if let result = match(patternIndex + 1, end, next) {
                            return result
                        }
                    }
                    return nil
                }
            }
            return match(0, 0, [:])
        }
    }
}

public enum EngineRoutes {
    public static func makeRouter() async -> Router {
        let router = Router()
        let pingResponse = HTTPResponse.text("OK", headers: EngineAPIHeaders.compatibility)
            .cachingSerialization()
        let headPingResponse = HTTPResponse(statusCode: 200, headers: EngineAPIHeaders.compatibility)
            .cachingSerialization()
        let versionResponse = HTTPResponse.json(
            value: DockerVersionResponse(
                apiVersion: DockerAPIVersion.current.description,
                minimumAPIVersion: DockerAPIVersion.minimum.description,
                version: "0.1.0",
                os: "linux",
                architecture: "arm64"
            )
        ).cachingSerialization()
        let infoResponse = HTTPResponse.json(
            value: DockerInfoResponse(
                architecture: "arm64",
                osType: "linux",
                operatingSystem: "macOS",
                serverVersion: "0.1.0"
            )
        ).cachingSerialization()
        await router.register(method: .get, path: "/_ping") { _ in
            pingResponse
        }
        await router.register(method: .head, path: "/_ping") { _ in
            headPingResponse
        }
        await router.register(method: .get, path: "/version") { _ in
            versionResponse
        }
        await router.register(method: .get, path: "/info") { _ in
            infoResponse
        }
        return router
    }
}

private enum EngineAPIHeaders {
    static let compatibility = [
        "API-Version": DockerAPIVersion.current.description,
        "Builder-Version": "2",
    ]
}
