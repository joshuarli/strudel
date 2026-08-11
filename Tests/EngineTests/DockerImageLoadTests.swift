@testable import Engine
import EngineModel
import Foundation
import Images
import Testing

@Test
func dockerSaveArchiveLoadsIntoTheNativeImageMetadataStore() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("strudel-image-load-test-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }

    let layer = Data([0x1f, 0x8b, 0x08, 0x00, 0x6c, 0x61, 0x79, 0x65, 0x72])
    let config = Data(
        "{\"architecture\":\"arm64\",\"os\":\"linux\",\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[]},\"config\":{\"Entrypoint\":[\"/bin/example\"],\"Cmd\":[\"serve\"]}}".utf8
    )
    let manifest = Data(
        "[{\"Config\":\"config.json\",\"RepoTags\":[\"example/load:latest\"],\"Layers\":[\"layer.tar\"]}]".utf8
    )
    let archive = root.appendingPathComponent("image.tar")
    try makeTar([
        ("manifest.json", manifest),
        ("config.json", config),
        ("layer.tar", layer),
    ]).write(to: archive)

    let store = EngineImageStore(stateRoot: root.appendingPathComponent("store", isDirectory: true))
    let loaded = try await store.importDockerArchive(at: archive)

    #expect(loaded.count == 1)
    #expect(loaded.first?.reference.rawValue == "docker.io/example/load:latest")
    let metadata = try await store.metadata(for: ImageReference("example/load:latest"))
    #expect(metadata.layerDigests.count == 1)
    #expect(metadata.mediaType == "application/vnd.oci.image.manifest.v1+json")
    let configuration = try await store.configuration(for: ImageReference("example/load:latest"))
    #expect(configuration.entrypoint == ["/bin/example"])
    #expect(configuration.command == ["serve"])
    let nativeSource = try await store.runtimeReference(for: ImageReference("example/load:latest"))
    #expect(nativeSource.rawValue.hasSuffix(".tar"))
    #expect(FileManager.default.fileExists(atPath: nativeSource.rawValue))

    // A second pull is a valid local cache lookup; no registry process/API is
    // implied by the native metadata boundary.
    let cached = try await store.pull(ImageReference("example/load:latest"))
    #expect(cached == loaded[0])
}

@Test
func dockerSaveArchiveAcceptsBuildKitGlobalPAXMetadata() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("strudel-buildkit-image-load-test-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }

    let config = Data("{\"architecture\":\"arm64\",\"os\":\"linux\",\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[]}}".utf8)
    let manifest = Data("[{\"Config\":\"config.json\",\"RepoTags\":[\"example/buildkit:latest\"],\"Layers\":[]}]".utf8)
    let archive = root.appendingPathComponent("image.tar")
    try makeTar(
        [
            ("manifest.json", manifest),
            ("config.json", config),
        ],
        globalPAX: Data("11 mtime=0\n".utf8),
        directories: ["blobs/"]
    ).write(to: archive)

    let store = EngineImageStore(stateRoot: root.appendingPathComponent("store", isDirectory: true))
    let loaded = try await store.importDockerArchive(at: archive)

    #expect(loaded.map(\.reference.rawValue) == ["docker.io/example/buildkit:latest"])
}

@Test
func registryPullRequiresTheNativeSmolVMSDK() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("strudel-image-pull-test-" + UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = EngineImageStore(stateRoot: root)

    do {
        _ = try await store.pull(ImageReference("alpine"))
        Issue.record("expected registry pull to require the native SDK")
    } catch let error as EngineImageStoreError {
        #expect(error == .nativeSDKUnavailable)
    }
}

@Test
func buildContextArchiveExtractsEveryHeaderUsingRelativeOffsets() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("strudel-build-context-test-" + UUID().uuidString, isDirectory: true)
    let context = root.appendingPathComponent("context", isDirectory: true)
    let archive = root.appendingPathComponent("context.tar")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }

    try makeTar([
        ("Dockerfile", Data("FROM scratch\n".utf8)),
        ("nested/message.txt", Data("native tar extraction\n".utf8)),
    ]).write(to: archive)

    #expect(try BuildContextArchive.extract(archive, to: context).isEmpty)
    #expect(try Data(contentsOf: context.appendingPathComponent("Dockerfile")) == Data("FROM scratch\n".utf8))
    #expect(try Data(contentsOf: context.appendingPathComponent("nested/message.txt")) == Data("native tar extraction\n".utf8))
}

@Test
func buildContextArchiveDecodesGzipWrappedComposeData() throws {
    // gzip("hello") with no optional header fields. This confirms the wrapper
    // parser hands raw DEFLATE bytes—not a gzip stream—to Compression.
    let gzip = Data([
        0x1f, 0x8b, 0x08, 0, 0, 0, 0, 0, 0, 0x03,
        0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0,
        0x86, 0xa6, 0x10, 0x36, 0x05, 0, 0, 0,
    ])

    #expect(try BuildContextArchive.decompressedArchiveData(gzip) == Data("hello".utf8))
}

/// Writes the uncompressed POSIX tar subset consumed by the native image
/// importer. The importer itself handles archives produced by Docker and
/// BuildKit; this fixture keeps the test independent from archive frameworks.
private func makeTar(
    _ entries: [(String, Data)],
    globalPAX: Data? = nil,
    directories: [String] = []
) -> Data {
    var archive = Data()
    if let globalPAX {
        appendTarMember(name: "GlobalPax", contents: globalPAX, type: 103, to: &archive)
    }
    for directory in directories {
        appendTarMember(name: directory, contents: Data(), type: 53, to: &archive)
    }
    for (name, contents) in entries {
        appendTarMember(name: name, contents: contents, type: 0, to: &archive)
    }
    archive.append(Data(repeating: 0, count: 1024))
    return archive
}

private func appendTarMember(name: String, contents: Data, type: UInt8, to archive: inout Data) {
    var header = Data(repeating: 0, count: 512)
    put(Data(name.utf8), in: &header, at: 0, maxLength: 100)
    put(Data("0000644".utf8), in: &header, at: 100, maxLength: 8)
    put(Data(octal(contents.count, width: 11).utf8), in: &header, at: 124, maxLength: 12)
    header[156] = type
    put(Data("ustar\0".utf8), in: &header, at: 257, maxLength: 6)
    // The reader intentionally does not trust tar checksums, but writing a
    // valid one makes this fixture useful to independent archive tools.
    for index in 148..<156 { header[index] = 0x20 }
    let checksum = header.reduce(0) { $0 + Int($1) }
    put(Data((octal(checksum, width: 6) + "\0 ").utf8), in: &header, at: 148, maxLength: 8)
    archive.append(header)
    archive.append(contents)
    archive.append(Data(repeating: 0, count: (512 - contents.count % 512) % 512))
}

private func put(_ bytes: Data, in destination: inout Data, at offset: Int, maxLength: Int) {
    let length = min(bytes.count, maxLength)
    destination.replaceSubrange(offset..<(offset + length), with: bytes.prefix(length))
}

private func octal(_ value: Int, width: Int) -> String {
    let digits = String(value, radix: 8)
    return String(repeating: "0", count: max(0, width - digits.utf8.count)) + digits
}
