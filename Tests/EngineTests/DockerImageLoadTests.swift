import Containerization
import ContainerizationArchive
import EngineModel
import Foundation
import Images
import Testing

@Test
func dockerSaveArchiveLoadsIntoTheNativeImageStore() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("strudel-image-load-test-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }

    let layer = Data("layer bytes".utf8)
    let config = Data(
        ("{\"architecture\":\"arm64\",\"os\":\"linux\",\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[\"sha256:" +
            String(repeating: "0", count: 64) + "\"]},\"config\":{}}" ).utf8
    )
    let manifest = Data(
        """
        [{"Config":"config.json","RepoTags":["example/load:latest"],"Layers":["layer.tar"]}]
        """.utf8
    )
    let archive = root.appendingPathComponent("image.tar")
    let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: archive)
    try writeArchiveEntry(manifest, named: "manifest.json", to: writer)
    try writeArchiveEntry(config, named: "config.json", to: writer)
    try writeArchiveEntry(layer, named: "layer.tar", to: writer)
    try writer.finishEncoding()

    let nativeStore = try Containerization.ImageStore(
        path: root.appendingPathComponent("store", isDirectory: true)
    )
    let store = EngineImageStore(nativeStore: nativeStore)
    let loaded = try await store.importDockerArchive(at: archive)

    #expect(loaded.count == 1)
    #expect(loaded.first?.reference.rawValue == "docker.io/example/load:latest")
    _ = try await nativeStore.get(reference: "docker.io/example/load:latest")
}

private func writeArchiveEntry(
    _ data: Data,
    named name: String,
    to writer: ArchiveWriter
) throws {
    let entry = WriteEntry()
    entry.path = name
    entry.fileType = .regular
    entry.permissions = 0o644
    entry.owner = 1000
    entry.group = 1000
    entry.size = numericCast(data.count)
    try writer.writeEntry(entry: entry, data: data)
}
