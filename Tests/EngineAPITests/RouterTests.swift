import EngineAPI
import Testing

@Test
func pingRouteAcceptsVersionPrefix() async {
    let router = await EngineRoutes.makeRouter()
    let response = await router.respond(to: HTTPRequest(method: .get, path: "/v1.52/_ping"))

    #expect(response.statusCode == 200)
    #expect(String(data: response.body, encoding: .utf8) == "OK")
}

@Test
func unknownRouteReturnsDockerError() async {
    let router = await EngineRoutes.makeRouter()
    let response = await router.respond(to: HTTPRequest(method: .get, path: "/missing"))

    #expect(response.statusCode == 404)
}
