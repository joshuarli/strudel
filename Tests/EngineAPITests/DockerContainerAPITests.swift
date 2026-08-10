import EngineAPI
import EngineModel
import Foundation
import Testing

@Test
func dockerContainerCreateDecodesTypedTCPPortBindingsAndNetworkMode() throws {
    let request = try JSONDecoder().decode(
        DockerContainerCreateRequest.self,
        from: Data(
            """
            {
              "Image": "nginx",
              "HostConfig": {
                "NetworkMode": "application",
                "PortBindings": {"80/tcp": [{"HostIp": "127.0.0.1", "HostPort": "8080"}]}
              }
            }
            """.utf8
        )
    )

    #expect(request.networkMode == "application")
    #expect(request.publishedPorts == [PublishedPort(hostPort: 8080, containerPort: 80)])
}

@Test
func dockerContainerCreateRejectsNonLoopbackAndMalformedPublishedPortBindings() throws {
    #expect(throws: DockerContainerAPIError.unsupportedPublishedHostAddress("0.0.0.0")) {
        _ = try JSONDecoder().decode(
            DockerContainerCreateRequest.self,
            from: Data("{\"Image\":\"nginx\",\"HostConfig\":{\"PortBindings\":{\"80/tcp\":[{\"HostIp\":\"0.0.0.0\",\"HostPort\":\"8080\"}]}}}".utf8)
        )
    }
    #expect(throws: DockerContainerAPIError.invalidPortBinding) {
        _ = try JSONDecoder().decode(
            DockerContainerCreateRequest.self,
            from: Data("{\"Image\":\"nginx\",\"HostConfig\":{\"PortBindings\":{\"invalid\":[{\"HostPort\":\"8080\"}]}}}".utf8)
        )
    }
}

@Test
func dockerContainerCreateDecodesComposeEnvironmentMountNetworkAndHealthContracts() throws {
    let request = try JSONDecoder().decode(
        DockerContainerCreateRequest.self,
        from: Data(
            """
            {
              "Image": "postgres:16",
              "Env": ["POSTGRES_PASSWORD=secret"],
              "WorkingDir": "/srv",
              "HostConfig": {
                "Binds": ["/tmp/project:/srv:ro"],
                "NetworkMode": "project_default"
              },
              "NetworkingConfig": {
                "project_default": {
                  "Aliases": ["db"],
                  "IPAMConfig": {"IPv4Address": "10.88.0.4"}
                }
              },
              "Healthcheck": {
                "Test": ["CMD-SHELL", "pg_isready"],
                "Interval": 1000000000,
                "Timeout": 500000000,
                "Retries": 4
              }
            }
            """.utf8
        )
    )

    #expect(request.environment == ["POSTGRES_PASSWORD=secret"])
    #expect(request.workingDirectory == "/srv")
    #expect(request.binds == ["/tmp/project:/srv:ro"])
    #expect(request.networkingConfig["project_default"]?.aliases == ["db"])
    #expect(request.networkingConfig["project_default"]?.ipv4Address == "10.88.0.4")
    #expect(request.healthcheck?.command == ["/bin/sh", "-c", "pg_isready"])
    #expect(request.healthcheck?.retries == 4)
}

@Test
func dockerContainerCreatePreservesComposeLabels() throws {
    let request = try JSONDecoder().decode(
        DockerContainerCreateRequest.self,
        from: Data("{\"Image\":\"alpine\",\"Labels\":{\"com.docker.compose.project\":\"demo\"}}".utf8)
    )

    #expect(request.labels["com.docker.compose.project"] == "demo")
}

@Test
func dockerContainerSummaryEncodesComposeLabelsAndNetworkSettings() throws {
    let summary = DockerContainerSummary(
        id: "container-id",
        names: ["/demo-app-1"],
        image: "demo:latest",
        command: "sh",
        created: 0,
        state: "running",
        status: "Up",
        labels: ["com.docker.compose.project": "demo"],
        networkSettings: DockerContainerNetworkSettings(
            networks: [
                "demo_default": DockerContainerNetworkEndpoint(
                    networkID: "network-id",
                    endpointID: "endpoint-id",
                    gateway: "10.88.0.1",
                    ipAddress: "10.88.0.2",
                    ipPrefixLength: 24,
                    aliases: ["app"]
                )
            ]
        )
    )

    let object = try #require(
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(summary)) as? [String: Any]
    )
    #expect((object["Labels"] as? [String: String])?["com.docker.compose.project"] == "demo")
    let networkSettings = try #require(object["NetworkSettings"] as? [String: Any])
    let networks = try #require(networkSettings["Networks"] as? [String: Any])
    let endpoint = try #require(networks["demo_default"] as? [String: Any])
    #expect(endpoint["NetworkID"] as? String == "network-id")
    #expect(endpoint["IPAddress"] as? String == "10.88.0.2")
}

@Test
func dockerContainerStatsUsesDockerWireFieldNames() throws {
    let stats = DockerContainerStats(
        read: "2026-08-09T20:00:00Z",
        preread: "2026-08-09T19:59:00Z",
        pidsStats: DockerPidsStats(current: 2, limit: 128),
        blockIOStats: DockerBlockIOStats(readBytes: 10, writeBytes: 20, readOperations: 1, writeOperations: 2),
        cpuStats: DockerCPUStats(
            usage: DockerCPUUsage(totalUsage: 3, userUsage: 2, systemUsage: 1),
            systemCPUUsage: 4,
            onlineCPUs: 1,
            throttling: DockerCPUThrottling(periods: 5, throttledPeriods: 6, throttledTime: 7)
        ),
        preCPUStats: DockerCPUStats(
            usage: DockerCPUUsage(totalUsage: 1, userUsage: 1, systemUsage: 0),
            systemCPUUsage: 2,
            onlineCPUs: 1,
            throttling: DockerCPUThrottling(periods: 3, throttledPeriods: 0, throttledTime: 0)
        ),
        memoryStats: DockerMemoryStats(
            usage: 8,
            maxUsage: 9,
            limit: 10,
            stats: DockerMemoryCounters(cache: 1)
        ),
        networks: [
            "eth0": DockerNetworkStats(
                receivedBytes: 1,
                receivedPackets: 2,
                receivedErrors: 3,
                transmittedBytes: 4,
                transmittedPackets: 5,
                transmittedErrors: 6
            )
        ]
    )

    let object = try #require(
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(stats)) as? [String: Any]
    )
    #expect(object["precpu_stats"] != nil)
    #expect(object["pids_stats"] != nil)
    #expect(object["blkio_stats"] != nil)
    #expect(object["cpu_stats"] != nil)
    #expect(object["memory_stats"] != nil)
    #expect(object["networks"] != nil)
}
