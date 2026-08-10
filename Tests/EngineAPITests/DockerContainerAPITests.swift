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
