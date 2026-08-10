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
