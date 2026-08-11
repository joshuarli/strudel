import Foundation
import Runtime
import SmolVMSDK
import Testing

@Test
func dockerHostSpecificationUsesPersistentStorageAndSocketBridge() throws {
    let configuration = try DockerHostConfiguration(
        stateDirectory: URL(fileURLWithPath: "/tmp/strudel-state/docker-host"),
        socketPath: URL(fileURLWithPath: "/tmp/strudel.sock"),
        composeRoot: URL(fileURLWithPath: "/tmp", isDirectory: true),
        publishedPorts: [SmolVMPortMapping(host: 8080, guest: 8080)]
    )

    let specification = configuration.machineSpecification

    #expect(specification.name == "strudel-docker-host-v1")
    #expect(specification.image == nil)
    #expect(specification.persistent)
    #expect(specification.mounts == [
        SmolVMHostMount(
            source: URL(fileURLWithPath: "/tmp", isDirectory: true),
            target: "/tmp",
            readOnly: false
        ),
    ])
    #expect(specification.ports == [SmolVMPortMapping(host: 8080, guest: 8080)])
    #expect(specification.publishedSockets.isEmpty)
    #expect(specification.dockerSocket == URL(fileURLWithPath: "/tmp/strudel.sock"))
    #expect(specification.resources?.network == true)
    #expect(specification.resources?.storageGiB == 20)
}

@Test
func dockerHostRequiresAShortUnixSocketPath() {
    let path = "/tmp/" + String(repeating: "x", count: 100) + ".sock"

    #expect(throws: DockerHostVMError.self) {
        try DockerHostConfiguration(
            stateDirectory: URL(fileURLWithPath: "/tmp/strudel-state/docker-host"),
            socketPath: URL(fileURLWithPath: path)
        )
    }
}

@Test
func dockerHostRequiresAnExistingComposeRoot() {
    #expect(throws: DockerHostVMError.self) {
        try DockerHostConfiguration(
            stateDirectory: URL(fileURLWithPath: "/tmp/strudel-state/docker-host"),
            socketPath: URL(fileURLWithPath: "/tmp/strudel.sock"),
            composeRoot: URL(fileURLWithPath: "/tmp/strudel-missing-compose-root")
        )
    }
}

@Test
func dockerHostBootstrapMountsDurableStorageBeforeStartingDockerd() throws {
    let configuration = try DockerHostConfiguration(
        stateDirectory: URL(fileURLWithPath: "/tmp/strudel-state/docker-host"),
        socketPath: URL(fileURLWithPath: "/tmp/strudel.sock")
    )

    let script = configuration.bootstrapCommand[2]

    #expect(!script.contains("apk add --no-cache docker"))
    #expect(script.contains("dockerd is absent from the staged smolvm agent rootfs"))
    #expect(script.contains("mount --bind /storage/docker /var/lib/docker"))
    #expect(script.contains("--data-root=/storage/docker"))
    #expect(script.contains("--host=unix:///var/run/docker.sock"))
    #expect(script.contains("--storage-driver=overlay2"))
    #expect(script.contains("docker info"))
}
