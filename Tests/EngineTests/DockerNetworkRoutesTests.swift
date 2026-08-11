@testable import Engine
import EngineAPI
import EngineModel
import Foundation
import Images
import Runtime
import Testing

@Test
func dockerLogFilteringHonorsStreamsTailTimeWindowsAndTimestamps() throws {
    let old = Date(timeIntervalSince1970: 1_700_000_000)
    let current = Date(timeIntervalSince1970: 1_700_000_100)
    let chunks = [
        ProcessOutputChunk(stream: .stdout, data: Data("old\n".utf8), timestamp: old),
        ProcessOutputChunk(stream: .stderr, data: Data("warning\n".utf8), timestamp: current),
        ProcessOutputChunk(stream: .stdout, data: Data("new\n".utf8), timestamp: current)
    ]
    let request = try DockerLogsRequest(
        stdout: true,
        stderr: false,
        timestamps: true,
        tail: 1,
        since: Date(timeIntervalSince1970: 1_700_000_050)
    )
    let filtered = DockerEngine.filteredLogs(chunks, request: request)
    #expect(filtered.count == 1)
    let encoded = DockerEngine.encodedLogChunk(
        filtered[0],
        io: ContainerIOConfiguration(),
        timestamps: request.timestamps
    )
    #expect(encoded.count > filtered[0].data.count + 8)
}

@Test
func dockerNetworkRoutesCreateListInspectAndRemoveBridgeNetwork() async throws {
    let router = await EngineRoutes.makeRouter()
    let engine = DockerEngine(
        images: testImageStore(),
        runtime: UnavailableRuntime()
    )
    await DockerEngineRoutes.register(on: router, engine: engine)

    let createBody = Data(
        """
        {
          "Name": "application",
          "Driver": "bridge",
          "IPAM": {"Driver": "default", "Config": [{"Subnet": "10.42.0.0/24", "Gateway": "10.42.0.1"}]},
          "Labels": {"com.example.environment": "test"}
        }
        """.utf8
    )
    let create = await router.respond(to: HTTPRequest(method: .post, path: "/networks/create", body: createBody))
    #expect(create.statusCode == 201)
    let createJSON = try #require(
        try JSONSerialization.jsonObject(with: create.body) as? [String: Any]
    )
    let id = try #require(createJSON["Id"] as? String)

    let list = await router.respond(to: HTTPRequest(method: .get, path: "/networks"))
    #expect(list.statusCode == 200)
    let listJSON = try #require(
        try JSONSerialization.jsonObject(with: list.body) as? [[String: Any]]
    )
    #expect(listJSON.count == 1)
    #expect(listJSON[0]["Name"] as? String == "application")
    #expect(listJSON[0]["Driver"] as? String == "bridge")

    let inspect = await router.respond(to: HTTPRequest(method: .get, path: "/networks/\(id)"))
    #expect(inspect.statusCode == 200)
    let inspectJSON = try #require(
        try JSONSerialization.jsonObject(with: inspect.body) as? [String: Any]
    )
    #expect(inspectJSON["Name"] as? String == "application")
    let containers = try #require(inspectJSON["Containers"] as? [String: Any])
    #expect(containers.isEmpty)
    let ipam = try #require(inspectJSON["IPAM"] as? [String: Any])
    let configurations = try #require(ipam["Config"] as? [[String: Any]])
    #expect(configurations.count == 1)
    #expect(configurations[0]["Subnet"] as? String == "10.42.0.0/24")
    #expect(configurations[0]["Gateway"] as? String == "10.42.0.1")

    let remove = await router.respond(to: HTTPRequest(method: .delete, path: "/networks/application"))
    #expect(remove.statusCode == 204)
    let emptyList = await router.respond(to: HTTPRequest(method: .get, path: "/networks"))
    let emptyNetworkList = try #require(try JSONSerialization.jsonObject(with: emptyList.body) as? [[String: Any]])
    #expect(emptyNetworkList.isEmpty)
}

@Test
func dockerNetworkRoutesRejectUnsupportedConfigurationWithoutCreatingNetwork() async throws {
    let router = await EngineRoutes.makeRouter()
    let engine = DockerEngine(
        images: testImageStore(),
        runtime: UnavailableRuntime()
    )
    await DockerEngineRoutes.register(on: router, engine: engine)

    let unsupported = await router.respond(
        to: HTTPRequest(
            method: .post,
            path: "/networks/create",
            body: Data("{\"Name\":\"ipv6\",\"EnableIPv6\":true}".utf8)
        )
    )
    #expect(unsupported.statusCode == 400)
    let error = try #require(
        try JSONSerialization.jsonObject(with: unsupported.body) as? [String: Any]
    )
    #expect(error["message"] as? String == "network feature IPv6 is not supported")

    let list = await router.respond(to: HTTPRequest(method: .get, path: "/networks"))
    let networkList = try #require(try JSONSerialization.jsonObject(with: list.body) as? [[String: Any]])
    #expect(networkList.isEmpty)
}

@Test
func dockerNetworkRoutesPersistIPAMAllocationRangeAndAuxiliaryAddresses() async throws {
    let router = await EngineRoutes.makeRouter()
    let engine = DockerEngine(
        images: testImageStore(),
        runtime: UnavailableRuntime()
    )
    await DockerEngineRoutes.register(on: router, engine: engine)

    let create = await router.respond(
        to: HTTPRequest(
            method: .post,
            path: "/networks/create",
            body: Data(
                """
                {"Name":"ipam-range","IPAM":{"Config":[{"Subnet":"10.42.0.0/24","IPRange":"10.42.0.128/25","AuxAddress":{"dns":"10.42.0.10"}}]}}
                """.utf8
            )
        )
    )
    #expect(create.statusCode == 201)
    let id = try #require((try JSONSerialization.jsonObject(with: create.body) as? [String: Any])?["Id"] as? String)

    let inspect = await router.respond(to: HTTPRequest(method: .get, path: "/networks/\(id)"))
    #expect(inspect.statusCode == 200)
    let json = try #require(try JSONSerialization.jsonObject(with: inspect.body) as? [String: Any])
    let ipam = try #require(json["IPAM"] as? [String: Any])
    let config = try #require((ipam["Config"] as? [[String: Any]])?.first)
    #expect(config["IPRange"] as? String == "10.42.0.128/25")
    #expect((config["AuxiliaryAddresses"] as? [String: String])?.values.contains("10.42.0.10") == true)
}

@Test
func containerCreateStillRequiresAnExistingImageBeforePublishingPorts() async throws {
    let router = await EngineRoutes.makeRouter()
    let engine = DockerEngine(
        images: testImageStore(),
        runtime: UnavailableRuntime()
    )
    await DockerEngineRoutes.register(on: router, engine: engine)

    let response = await router.respond(
        to: HTTPRequest(
            method: .post,
            path: "/containers/create",
            body: Data("{\"Image\":\"missing\",\"HostConfig\":{\"PortBindings\":{\"80/tcp\":[{\"HostPort\":\"8080\"}]}}}".utf8)
        )
    )
    #expect(response.statusCode == 404)
    let error = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    #expect(error["message"] as? String == "No such image: docker.io/library/missing:latest")
}

@Test
func dockerBuildRouteReportsTheMissingBuildKitBackendPrecisely() async throws {
    let router = await EngineRoutes.makeRouter()
    let engine = DockerEngine(
        images: testImageStore(),
        runtime: UnavailableRuntime()
    )
    await DockerEngineRoutes.register(on: router, engine: engine)

    let response = await router.respond(
        to: HTTPRequest(
            method: .post,
            path: "/build?t=example:latest",
            body: Data("tar-context".utf8)
        )
    )
    #expect(response.statusCode == 501)
    let object = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    #expect(object["message"] as? String == "Dockerfile builds require a running BuildKit backend")
}

@Test
func dockerBuildRouteIgnoresComposeEmptyCacheSentinels() async throws {
    let router = await EngineRoutes.makeRouter()
    let engine = DockerEngine(images: testImageStore(), runtime: UnavailableRuntime())
    await DockerEngineRoutes.register(on: router, engine: engine)

    let response = await router.respond(
        to: HTTPRequest(
            method: .post,
            path: "/build?t=example:latest&cachefrom=null&cacheto=%5B%22%22%5D",
            body: Data("tar-context".utf8)
        )
    )

    // Parsing reached the deliberately unavailable backend, proving Compose's
    // empty cache sentinel did not become an invalid cache reference.
    #expect(response.statusCode == 501)
}

private func testImageStore() -> EngineImageStore {
    EngineImageStore(
        stateRoot: FileManager.default.temporaryDirectory
            .appendingPathComponent("strudel-network-tests-" + UUID().uuidString, isDirectory: true)
    )
}

private struct UnavailableRuntime: Runtime {
    func prepare(_ specification: RuntimeSpecification) async throws { _ = specification; throw RuntimeError.notImplemented }
    func start(_ containerID: ContainerID) async throws { _ = containerID; throw RuntimeError.notImplemented }
    func wait(_ containerID: ContainerID) async throws -> ProcessOutput { _ = containerID; throw RuntimeError.notImplemented }
    func outputSnapshot(for containerID: ContainerID) async throws -> [ProcessOutputChunk] { _ = containerID; throw RuntimeError.notImplemented }
    func outputStream(for containerID: ContainerID) async throws -> AsyncStream<ProcessOutputChunk> { _ = containerID; throw RuntimeError.notImplemented }
    func writeStdin(_ data: Data, to containerID: ContainerID) async throws { _ = data; _ = containerID; throw RuntimeError.notImplemented }
    func closeStdin(for containerID: ContainerID) async throws { _ = containerID; throw RuntimeError.notImplemented }
    func signal(_ signal: Int32, to containerID: ContainerID) async throws { _ = signal; _ = containerID; throw RuntimeError.notImplemented }
    func resize(_ size: RuntimeTerminalSize, for containerID: ContainerID) async throws { _ = size; _ = containerID; throw RuntimeError.notImplemented }
    func prepareExec(_ specification: RuntimeExecSpecification) async throws { _ = specification; throw RuntimeError.notImplemented }
    func startExec(_ id: ExecID) async throws { _ = id; throw RuntimeError.notImplemented }
    func waitExec(_ id: ExecID) async throws -> ProcessOutput { _ = id; throw RuntimeError.notImplemented }
    func execOutputStream(for id: ExecID) async throws -> AsyncStream<ProcessOutputChunk> { _ = id; throw RuntimeError.notImplemented }
    func writeExecStdin(_ data: Data, to id: ExecID) async throws { _ = data; _ = id; throw RuntimeError.notImplemented }
    func closeExecStdin(for id: ExecID) async throws { _ = id; throw RuntimeError.notImplemented }
    func resizeExec(_ id: ExecID, to size: RuntimeTerminalSize) async throws { _ = id; _ = size; throw RuntimeError.notImplemented }
    func stop(_ containerID: ContainerID) async throws { _ = containerID; throw RuntimeError.notImplemented }
    func destroy(_ containerID: ContainerID) async throws { _ = containerID; throw RuntimeError.notImplemented }
}
