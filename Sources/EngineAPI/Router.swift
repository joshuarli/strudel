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
        guard let text = String(data: rawData, encoding: .utf8) else {
            throw HTTPParseError.invalidEncoding
        }

        let sections = text.components(separatedBy: "\r\n\r\n")
        guard let headerSection = sections.first else {
            throw HTTPParseError.malformed
        }
        let lines = headerSection.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            throw HTTPParseError.malformed
        }
        let requestParts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard requestParts.count == 3,
              let method = HTTPMethod(rawValue: requestParts[0]) else {
            throw HTTPParseError.malformed
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else {
                throw HTTPParseError.malformed
            }
            headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
        }

        let bodyOffset = headerSection.utf8.count + 4
        let declaredLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyEnd = min(rawData.count, bodyOffset + declaredLength)
        let body = bodyOffset <= rawData.count ? rawData[bodyOffset..<bodyEnd] : Data()
        let trailingData = bodyEnd < rawData.count ? rawData[bodyEnd...] : Data()
        let target = Self.parseTarget(requestParts[1])
        self.init(
            method: method,
            path: target.path,
            headers: headers,
            body: Data(body),
            bodyFile: nil,
            queryItems: target.queryItems,
            pathParameters: [:],
            trailingData: Data(trailingData)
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
        let header = try HTTPRequest(rawData: headerData)
        self.init(
            method: header.method,
            path: header.path,
            headers: header.headers,
            body: body,
            bodyFile: bodyFile,
            queryItems: header.queryItems,
            pathParameters: [:],
            trailingData: trailingData
        )
    }

    private static func parseTarget(_ target: String) -> (path: String, queryItems: [HTTPQueryItem]) {
        guard let components = URLComponents(string: target), !components.path.isEmpty else {
            return (target, [])
        }
        return (
            components.path,
            (components.queryItems ?? []).map { HTTPQueryItem(name: $0.name, value: $0.value) }
        )
    }
}

public struct HTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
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
        let reason = Self.reasonPhrase(for: statusCode)
        var result = Data("HTTP/1.1 \(statusCode) \(reason)\r\n".utf8)
        var allHeaders = headers
        allHeaders["Content-Length"] = String(body.count)
        allHeaders["Connection"] = "close"
        for (name, value) in allHeaders.sorted(by: { $0.key < $1.key }) {
            result.append(contentsOf: Data("\(name): \(value)\r\n".utf8))
        }
        result.append(contentsOf: Data("\r\n".utf8))
        result.append(body)
        return result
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
            for route in routes where route.method == request.method {
                if let pathParameters = route.pattern.bind(path) {
                    switch route.action {
                    case .response(let handler):
                        return await handler(request.binding(pathParameters: pathParameters))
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
            for route in routes where route.method == request.method {
                if let pathParameters = route.pattern.bind(path) {
                    let boundRequest = request.binding(pathParameters: pathParameters)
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

        init(_ rawValue: String) {
            self.rawValue = rawValue
            self.segments = rawValue.split(separator: "/", omittingEmptySubsequences: true).map { segment in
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
        }

        func bind(_ path: String) -> [String: String]? {
            let pathSegments = path.split(separator: "/", omittingEmptySubsequences: true)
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
        await router.register(method: .get, path: "/_ping") { _ in
            .text("OK", headers: EngineAPIHeaders.compatibility)
        }
        await router.register(method: .head, path: "/_ping") { _ in
            HTTPResponse(statusCode: 200, headers: EngineAPIHeaders.compatibility)
        }
        await router.register(method: .get, path: "/version") { _ in
            .json(
                value: DockerVersionResponse(
                    apiVersion: DockerAPIVersion.current.description,
                    minimumAPIVersion: DockerAPIVersion.minimum.description,
                    version: "0.1.0",
                    os: "linux",
                    architecture: "arm64"
                )
            )
        }
        await router.register(method: .get, path: "/info") { _ in
            .json(
                value: DockerInfoResponse(
                    architecture: "arm64",
                    osType: "linux",
                    operatingSystem: "macOS",
                    serverVersion: "0.1.0"
                )
            )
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
