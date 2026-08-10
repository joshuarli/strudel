import EngineModel
import Testing

@Test(arguments: [
    ("alpine", "docker.io/library/alpine:latest"),
    ("redis:7", "docker.io/library/redis:7"),
    ("acme/widget", "docker.io/acme/widget:latest"),
    ("ghcr.io/acme/widget:1", "ghcr.io/acme/widget:1"),
])
func canonicalDockerReferenceResolvesShorthand(input: String, expected: String) {
    #expect(ImageReference(input).canonicalDockerReference().rawValue == expected)
}
