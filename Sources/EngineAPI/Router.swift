import EngineModel
import Foundation

public enum HTTPMethod: String, Codable, Sendable {
    case get = "GET"
    case post = "POST"
    case put = "PUT"
    case delete = "DELETE"
    case head = "HEAD"
}

public struct HTTPRequest: Sendable, Equatable {
    public let method: HTTPMethod
    public let path: String
    public let headers: [String: String]
    public let body: Data

    public init(method: HTTPMethod, path: String, headers: [String: String] = [:], body: Data = Data()) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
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
        let body = bodyOffset <= rawData.count ? rawData.dropFirst(bodyOffset) : Data()
        self.init(method: method, path: requestParts[1], headers: headers, body: Data(body))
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
        case 400: "Bad Request"
        case 404: "Not Found"
        case 500: "Internal Server Error"
        case 505: "HTTP Version Not Supported"
        default: ""
        }
    }
}

public enum HTTPParseError: Error, Equatable, Sendable {
    case invalidEncoding
    case malformed
}

public actor Router {
    public typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    private var handlers: [String: Handler] = [:]

    public init() {}

    public func register(method: HTTPMethod, path: String, handler: @escaping Handler) {
        handlers[key(method: method, path: path)] = handler
    }

    public func respond(to request: HTTPRequest) async -> HTTPResponse {
        do {
            let path = try VersionNegotiation.routePath(for: request.path)
            guard let handler = handlers[key(method: request.method, path: path)] else {
                return .json(status: 404, value: DockerError("route not found"))
            }
            return await handler(request)
        } catch let error as DockerVersionError {
            return .json(status: 400, value: DockerError(error.message))
        } catch {
            return .json(status: 500, value: DockerError(String(describing: error)))
        }
    }

    private func key(method: HTTPMethod, path: String) -> String {
        "\(method.rawValue) \(path)"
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
