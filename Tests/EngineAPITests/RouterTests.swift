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
