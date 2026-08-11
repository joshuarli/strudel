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
                "EndpointsConfig": {
                  "project_default": {
                    "Aliases": ["db"],
                    "IPAMConfig": {"IPv4Address": "10.88.0.4"}
                  }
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
func dockerContainerCreateAcceptsBuildxNullEndpointConfiguration() throws {
    let request = try JSONDecoder().decode(
        DockerContainerCreateRequest.self,
        from: Data("{\"Image\":\"moby/buildkit\",\"NetworkingConfig\":{\"EndpointsConfig\":null}}".utf8)
    )

    #expect(request.networkingConfig.isEmpty)
}

@Test
func dockerContainerCreatePreservesRuntimeResourceAndIsolationRequests() throws {
    let request = try JSONDecoder().decode(
        DockerContainerCreateRequest.self,
        from: Data(
            """
            {
              "Image": "alpine",
              "HostConfig": {
                "Memory": 536870912,
                "NanoCpus": 1500000000,
                "ShmSize": 134217728,
                "ReadonlyRootfs": true,
                "Sysctls": {"net.ipv4.ip_forward": "1"},
                "CapAdd": ["NET_ADMIN"],
                "CapDrop": ["MKNOD"],
                "SecurityOpt": ["no-new-privileges"],
                "Init": true,
                "Dns": ["1.1.1.1"],
                "DnsSearch": ["example.test"],
                "DnsOptions": ["timeout:2"],
                "Tmpfs": {"/run": "rw,noexec,size=8m"},
                "ExtraHosts": ["host.test:10.0.0.4"]
              }
            }
            """.utf8
        )
    )

    try request.validateForCurrentRuntime()
    // The API boundary keeps the raw Docker units; Engine performs the typed
    // conversion after validation.
    #expect(request.hostConfiguration.memoryBytes == 536870912)
    #expect(request.hostConfiguration.nanoCPUs == 1500000000)
    #expect(request.hostConfiguration.shmSizeBytes == 134217728)
    #expect(request.hostConfiguration.readOnlyRootfs)
    #expect(request.hostConfiguration.sysctls["net.ipv4.ip_forward"] == "1")
    #expect(request.hostConfiguration.capAdd == ["NET_ADMIN"])
    #expect(request.hostConfiguration.capDrop == ["MKNOD"])
    #expect(request.hostConfiguration.initProcess)
    #expect(request.hostConfiguration.tmpfs["/run"] == "rw,noexec,size=8m")
    #expect(request.hostConfiguration.extraHosts == ["host.test:10.0.0.4"])
}

@Test
func dockerContainerCreateTreatsExplicitDockerDefaultSharedMemoryAsNonCustom() throws {
    let composeDefault = try JSONDecoder().decode(
        DockerContainerCreateRequest.self,
        from: Data("{\"Image\":\"alpine\",\"HostConfig\":{\"ShmSize\":67108864}}".utf8)
    )
    let custom = try JSONDecoder().decode(
        DockerContainerCreateRequest.self,
        from: Data("{\"Image\":\"alpine\",\"HostConfig\":{\"ShmSize\":134217728}}".utf8)
    )

    // Compose serializes Docker's default even where the Compose file does
    // not request `shm_size`; it must not become a runtime customization.
    #expect(composeDefault.hostConfiguration.shmSizeBytes == DockerHostConfiguration.defaultSharedMemorySizeBytes)
    #expect(composeDefault.hostConfiguration.customSharedMemorySizeInBytes == nil)
    #expect(custom.hostConfiguration.customSharedMemorySizeInBytes == 134217728)
}

@Test
func dockerContainerCreateTreatsEmptyImageDefaultFieldsAsUnspecified() throws {
    let request = try JSONDecoder().decode(
        DockerContainerCreateRequest.self,
        from: Data("{\"Image\":\"alpine\",\"WorkingDir\":\"\",\"User\":\"\",\"Hostname\":\"\"}".utf8)
    )

    #expect(request.workingDirectory == nil)
    #expect(request.user == nil)
    #expect(request.hostname == nil)
}

@Test
func dockerContainerEventCarriesComposeLabelsInActorAttributes() throws {
    let event = EngineEvent(
        action: .die,
        containerID: ContainerID("container-id"),
        attributes: ["com.docker.compose.project": "demo", "name": "demo-app-1"]
    )
    let object = try #require(
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any]
    )
    let actor = try #require(object["Actor"] as? [String: Any])
    let attributes = try #require(actor["Attributes"] as? [String: String])

    #expect(object["status"] as? String == "die")
    #expect(attributes["com.docker.compose.project"] == "demo")
    #expect(attributes["name"] == "demo-app-1")
}

@Test(arguments: [
    "MemorySwap",
    "MemoryReservation",
    "CpuPeriod",
    "CpuQuota",
    "CpuShares",
    "CpusetCpus",
    "PidsLimit"
])
func dockerContainerCreateRejectsUnsupportedResourceControls(field: String) throws {
    let value = field == "CpusetCpus" ? "\"0\"" : "1"
    let json = "{\"Image\":\"alpine\",\"HostConfig\":{\"\(field)\":\(value)}}"
    let request = try JSONDecoder().decode(
        DockerContainerCreateRequest.self,
        from: Data(json.utf8)
    )
    #expect(throws: DockerContainerAPIError.unsupportedHostConfiguration(field)) {
        try request.validateForCurrentRuntime()
    }
}

@Test
func dockerContainerUpdateDecodesRestartPolicyAndFixedResources() throws {
    let request = try JSONDecoder().decode(
        DockerContainerUpdateRequest.self,
        from: Data(
            """
            {
              "RestartPolicy": {"Name": "on-failure", "MaximumRetryCount": 3},
              "Memory": 536870912,
              "PidsLimit": 0
            }
            """.utf8
        )
    )

    #expect(request.restartPolicy?.name == "on-failure")
    #expect(request.restartPolicy?.maximumRetryCount == 3)
    #expect(request.memoryBytes == 536870912)
    #expect(request.pidsLimit == 0)
    #expect(try request.restartPolicy?.configuration().name == .onFailure)
}

@Test
func dockerLogsRequestMatchesDockerQueryDefaultsAndFilters() throws {
    let request = try DockerLogsRequest(queryItems: [
        HTTPQueryItem(name: "stdout", value: "0"),
        HTTPQueryItem(name: "stderr", value: "true"),
        HTTPQueryItem(name: "follow", value: "1"),
        HTTPQueryItem(name: "timestamps", value: "true"),
        HTTPQueryItem(name: "tail", value: "5"),
        HTTPQueryItem(name: "since", value: "1700000000")
    ])

    #expect(!request.stdout)
    #expect(request.stderr)
    #expect(request.follow)
    #expect(request.timestamps)
    #expect(request.tail == 5)
    #expect(request.since == Date(timeIntervalSince1970: 1_700_000_000))

    #expect(throws: DockerContainerAPIError.invalidLogsParameter("stdout and stderr cannot both be false")) {
        _ = try DockerLogsRequest(queryItems: [
            HTTPQueryItem(name: "stdout", value: "false"),
            HTTPQueryItem(name: "stderr", value: "0")
        ])
    }
}

@Test
func dockerContainerLogConfigurationSupportsJSONFileAndNoneOnly() throws {
    let jsonFile = try JSONDecoder().decode(
        DockerContainerCreateRequest.self,
        from: Data("{\"Image\":\"alpine\",\"HostConfig\":{\"LogConfig\":{\"Type\":\"none\"}}}".utf8)
    )
    try jsonFile.validateForCurrentRuntime()
    #expect(try jsonFile.hostConfiguration.logConfiguration.driver() == .none)

    let unsupported = try JSONDecoder().decode(
        DockerContainerCreateRequest.self,
        from: Data("{\"Image\":\"alpine\",\"HostConfig\":{\"LogConfig\":{\"Type\":\"syslog\"}}}".utf8)
    )
    #expect(throws: DockerContainerAPIError.unsupportedHostConfiguration("LogConfig.Type=syslog")) {
        try unsupported.validateForCurrentRuntime()
    }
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
