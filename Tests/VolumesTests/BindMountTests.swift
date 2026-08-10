import Foundation
import Testing
import Volumes

@Test
func bindMountRequiresAbsoluteTypedPathsAndExistingSource() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("strudel-bind-mount-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let source = try HostPath(root)
    let mount = try BindMount(
        source: source.url,
        destination: "/workspace/./source/../source",
        readOnly: true
    )

    #expect(mount.source == source)
    #expect(mount.destination.rawValue == "/workspace/source")
    #expect(mount.readOnly)
    try mount.validateSource()

    let missing = try HostPath(
        root.appendingPathComponent("does-not-exist", isDirectory: true)
    )
    let missingMount = BindMount(
        source: missing,
        destination: try ContainerPath("/workspace")
    )
    #expect(throws: BindMountError.self) {
        try missingMount.validateSource()
    }
}

@Test(arguments: ["relative", "", "/../escape"])
func mountPathsRejectUnsafeContainerDestinations(value: String) {
    #expect(throws: ContainerPathError.self) {
        _ = try ContainerPath(value)
    }
}

@Test
func hostPathRejectsNonFileURLs() {
    let url = URL(string: "https://example.com/source")!
    #expect(throws: HostPathError.self) {
        _ = try HostPath(url)
    }
}
