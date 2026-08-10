import EngineAPI
import Foundation
import Testing

@Test
func dockerImageReferencesEncodeAsValidatedDockerStrings() throws {
    let reference = try DockerImageReference("localhost:5000/team/app:dev")
    let encoded = try JSONEncoder().encode(reference)
    let decoded = try JSONDecoder().decode(DockerImageReference.self, from: encoded)

    #expect(decoded == reference)
    #expect(reference.containsTag)
    #expect((try JSONSerialization.jsonObject(with: encoded, options: [.fragmentsAllowed]) as? String) == reference.rawValue)
    #expect(throws: DockerImageAPIError.invalidReference("bad image")) {
        _ = try DockerImageReference("bad image")
    }
}

@Test
func dockerImageCreateRequestPreservesQueryWireShapeAndCurrentPlatformValidation() throws {
    let request = try JSONDecoder().decode(
        DockerImageCreateRequest.self,
        from: Data(
            """
            {"fromImage":"alpine","tag":"latest","platform":"linux/arm64/v8"}
            """.utf8
        )
    )

    try request.validateForCurrentRuntime()
    let encoded = try JSONEncoder().encode(request)
    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(object["fromImage"] as? String == "alpine")
    #expect(object["platform"] as? String == "linux/arm64/v8")
}

@Test
func dockerImageCreateAcceptsAnonymousDockerRegistryAuthAndRejectsCredentials() throws {
    for payload in [
        #"{"auths":{}}"#,
        #"{"username":"","password":"","serveraddress":"","auth":"","identitytoken":"","registrytoken":""}"#
    ] {
        let anonymousAuth = try DockerRegistryAuth(Data(payload.utf8).base64EncodedString())
        let anonymousRequest = DockerImageCreateRequest(
            fromImage: try DockerImageReference("alpine"),
            registryAuth: anonymousAuth
        )
        try anonymousRequest.validateForCurrentRuntime()
    }

    let credentialedAuth = try DockerRegistryAuth(
        Data(#"{"username":"user","password":"secret"}"#.utf8).base64EncodedString()
    )
    let credentialedRequest = DockerImageCreateRequest(
        fromImage: try DockerImageReference("alpine"),
        registryAuth: credentialedAuth
    )
    #expect(throws: DockerImageAPIError.unsupportedOperation(.create, .registryAuthenticationNotWired)) {
        try credentialedRequest.validateForCurrentRuntime()
    }
}

@Test
func dockerImageCreateRejectsArchiveSourceAndUnsupportedPlatform() throws {
    let archiveRequest = try JSONDecoder().decode(
        DockerImageCreateRequest.self,
        from: Data("{\"fromSrc\":\"-\"}".utf8)
    )
    #expect(throws: DockerImageAPIError.unsupportedCreateSource(.clientArchive)) {
        try archiveRequest.validateForCurrentRuntime()
    }

    let unsupportedPlatform = try DockerImagePlatform("linux/amd64")
    let unsupportedPlatformRequest = DockerImageCreateRequest(
        fromImage: try DockerImageReference("alpine"),
        platform: unsupportedPlatform
    )
    #expect(throws: DockerImageAPIError.unsupportedPlatform(unsupportedPlatform)) {
        try unsupportedPlatformRequest.validateForCurrentRuntime()
    }
}

@Test
func dockerImageArchiveRequestsValidateSupportedLoadAndUnsupportedExport() throws {
    let reference = try DockerImageReference("alpine")
    let get = DockerImageGetRequest(references: [reference])
    #expect(throws: DockerImageAPIError.unsupportedOperation(.get, .archiveExportRequiresAdapter)) {
        try get.validateForCurrentRuntime()
    }

    let ociArchive = DockerImageGetRequest(references: [reference], archiveFormat: .ociImageLayoutTar)
    #expect(throws: DockerImageAPIError.unsupportedArchiveMediaType(.ociImageLayoutTar)) {
        try ociArchive.validate()
    }

    let load = DockerImageLoadRequest(archiveFormat: .dockerSaveTar)
    try load.validateForCurrentRuntime()
}

@Test
func dockerImageResponsesDecodeDockerNullsAndUseDockerFieldNames() throws {
    let digest = "sha256:" + String(repeating: "a", count: 64)
    let response = try JSONDecoder().decode(
        DockerImageInspection.self,
        from: Data(
            """
            {
              "Id":"\(digest)",
              "Parent":"",
              "RepoTags":null,
              "RepoDigests":null,
              "Created":"2026-01-01T00:00:00Z",
              "Config":{"Cmd":null,"Entrypoint":null,"Labels":null},
              "Architecture":"arm64",
              "Os":"linux",
              "Size":123
            }
            """.utf8
        )
    )

    #expect(response.id.rawValue == digest)
    #expect(response.parent == nil)
    #expect(response.repoTags.isEmpty)
    #expect(response.config?.cmd.isEmpty == true)
    #expect(response.config?.labels.isEmpty == true)

    let deleted = try DockerImageReference("alpine:latest")
    let deleteResponse = DockerImageDeleteResponse(deleted: deleted)
    let encoded = try JSONEncoder().encode(deleteResponse)
    #expect(String(data: encoded, encoding: .utf8)?.contains("\"Deleted\":\"alpine:latest\"") == true)
}
