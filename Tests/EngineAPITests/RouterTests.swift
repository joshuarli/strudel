import EngineAPI
import Foundation
import Testing

@Test
func pingRouteAcceptsCurrentDockerVersionPrefix() async {
    let router = await EngineRoutes.makeRouter()
    let response = await router.respond(to: HTTPRequest(method: .get, path: "/v1.54/_ping"))

    #expect(response.statusCode == 200)
    #expect(String(data: response.body, encoding: .utf8) == "OK")
}

@Test
func headPingUsesTheDockerProbeSemantics() async {
    let router = await EngineRoutes.makeRouter()
    let response = await router.respond(to: HTTPRequest(method: .head, path: "/_ping"))

    #expect(response.statusCode == 200)
    #expect(response.body.isEmpty)
    #expect(response.headers["API-Version"] == "1.54")
}

@Test
func versionAndInfoAdvertiseTheCurrentDockerCompatibilityRange() async throws {
    let router = await EngineRoutes.makeRouter()
    let versionResponse = await router.respond(to: HTTPRequest(method: .get, path: "/v1.54/version"))
    let infoResponse = await router.respond(to: HTTPRequest(method: .get, path: "/v1.54/info"))

    #expect(versionResponse.statusCode == 200)
    #expect(infoResponse.statusCode == 200)

    let version = try JSONDecoder().decode(DockerVersionPayload.self, from: versionResponse.body)
    let info = try JSONDecoder().decode(DockerInfoPayload.self, from: infoResponse.body)
    #expect(version.apiVersion == "1.54")
    #expect(version.minimumAPIVersion == "1.40")
    #expect(info.architecture == "arm64")
    #expect(info.osType == "linux")
}

@Test(arguments: ["/v1.39/_ping", "/v1.55/_ping"])
func unsupportedDockerVersionsReturnAPreciseError(path: String) async throws {
    let router = await EngineRoutes.makeRouter()
    let response = await router.respond(to: HTTPRequest(method: .get, path: path))

    #expect(response.statusCode == 400)
    let error = try JSONDecoder().decode(DockerError.self, from: response.body)
    #expect(error.message.contains("API version"))
}

@Test
func unknownRouteReturnsDockerError() async {
    let router = await EngineRoutes.makeRouter()
    let response = await router.respond(to: HTTPRequest(method: .get, path: "/missing"))

    #expect(response.statusCode == 404)
}

@Test
func requestSeparatesRouteQueryAndJSONBody() throws {
    let body = #"{"Image":"alpine","Cmd":["echo","hello"]}"#
    let bodyData = Data(body.utf8)
    let header =
        "POST /v1.54/containers/create?name=hello HTTP/1.1\r\n" +
        "Host: docker\r\n" +
        "Content-Length: \(bodyData.count)\r\n" +
        "\r\n"
    let rawRequest = Data(
        header.utf8
    )
    var requestData = rawRequest
    requestData.append(bodyData)

    let request = try HTTPRequest(rawData: requestData)
    #expect(request.path == "/v1.54/containers/create")
    #expect(request.queryItems == [HTTPQueryItem(name: "name", value: "hello")])
    #expect(String(data: request.body, encoding: .utf8) == body)
}

@Test
func requestSeparatesHijackedBytesFromTheDeclaredHTTPBody() throws {
    let raw = "POST /v1.54/containers/example/attach HTTP/1.1\r\n" +
        "Host: docker\r\n" +
        "Content-Length: 0\r\n\r\nstdin"
    let request = try HTTPRequest(rawData: Data(raw.utf8))

    #expect(request.body.isEmpty)
    #expect(request.trailingData == Data("stdin".utf8))
}

@Test
func requestParserKeepsBinaryBodiesOpaque() throws {
    let body = Data([0, 0xff, 0x0a, 0x7f])
    var raw = Data(
        (
            "POST /images/load HTTP/1.1\r\n" +
            "Content-Length: \(body.count)\r\n\r\n"
        ).utf8
    )
    raw.append(body)

    let request = try HTTPRequest(rawData: raw)

    #expect(request.body == body)
    #expect(request.trailingData.isEmpty)
}

@Test
func requestParserDecodesCommonQueryItemForms() throws {
    let request = try HTTPRequest(
        rawData: Data(
            "GET /containers/json?name=hello%20world&flag&empty= HTTP/1.1\r\n\r\n".utf8
        )
    )

    #expect(request.path == "/containers/json")
    #expect(
        request.queryItems == [
            HTTPQueryItem(name: "name", value: "hello world"),
            HTTPQueryItem(name: "flag", value: nil),
            HTTPQueryItem(name: "empty", value: "")
        ]
    )
}

@Test
func routerBindsNamedPathParameters() async {
    let router = Router()
    await router.register(method: .post, path: "/containers/{id}/start") { request in
        .text(request.pathParameters["id"] ?? "missing")
    }

    let response = await router.respond(
        to: HTTPRequest(method: .post, path: "/v1.54/containers/container-123/start")
    )
    #expect(response.statusCode == 200)
    #expect(String(data: response.body, encoding: .utf8) == "container-123")
}

@Test
func dockerLogFrameUsesTheDocumentedEightByteMultiplexHeader() {
    let frame = DockerLogFrame(stream: .stdout, payload: Data("ok".utf8))

    #expect(frame.encoded() == Data([1, 0, 0, 0, 0, 0, 0, 2, 111, 107]))
}

private struct DockerVersionPayload: Decodable {
    let apiVersion: String
    let minimumAPIVersion: String

    enum CodingKeys: String, CodingKey {
        case apiVersion = "ApiVersion"
        case minimumAPIVersion = "MinAPIVersion"
    }
}

private struct DockerInfoPayload: Decodable {
    let architecture: String
    let osType: String

    enum CodingKeys: String, CodingKey {
        case architecture = "Architecture"
        case osType = "OSType"
    }
}
