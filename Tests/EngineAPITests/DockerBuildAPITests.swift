import Build
import EngineAPI
import EngineModel
import Foundation
import Testing

@Test
func dockerBuildRequestPreservesBuildKitCacheReferences() throws {
    let request = DockerBuildRequest(
        tag: ImageReference("example/app:latest"),
        cacheFrom: ["type=local,src=/tmp/cache"],
        cacheTo: ["type=local,dest=/tmp/cache,mode=max"]
    )

    try request.validateForCurrentRuntime()
    #expect(request.cacheFrom == ["type=local,src=/tmp/cache"])
    #expect(request.cacheTo == ["type=local,dest=/tmp/cache,mode=max"])
}

@Test
func dockerBuildRequestRejectsNulCacheReferences() {
    let request = DockerBuildRequest(
        tag: ImageReference("example/app:latest"),
        cacheFrom: ["type=local,src=/tmp/cache\0"]
    )

    #expect(throws: DockerBuildAPIError.invalidCacheReference) {
        try request.validateForCurrentRuntime()
    }
}

@Test
func dockerBuildPruneResponseUsesDockerFieldNames() throws {
    let response = DockerBuildPruneResponse(
        cachesDeleted: ["cache-id"],
        spaceReclaimed: 4096
    )
    let object = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? [String: Any]
    )

    #expect(object["CachesDeleted"] as? [String] == ["cache-id"])
    #expect(object["SpaceReclaimed"] as? Int == 4096)
}
