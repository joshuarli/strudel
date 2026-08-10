import Build
import EngineModel
import Foundation
import Testing

@Test
func buildKitSocketPathAndRemoteURIAreValidatedAsUnixEndpoints() throws {
    let socket = try BuildKitSocketPath(path: "/tmp/strudel-buildkit.sock")
    let endpoint = BuildKitRemoteEndpoint(unixSocket: socket)

    #expect(endpoint.uri == "unix:///tmp/strudel-buildkit.sock")
    #expect(try BuildKitRemoteEndpoint(uri: endpoint.uri) == endpoint)

    #expect(throws: BuildKitPathError.notAbsolute) {
        _ = try BuildKitSocketPath(path: "relative/buildkit.sock")
    }
    #expect(throws: BuildKitPathError.nonCanonical) {
        _ = try BuildKitSocketPath(path: "/tmp/../buildkit.sock")
    }
    #expect(throws: BuildKitPathError.exceedsUnixSocketLimit(BuildKitSocketPath.maximumUTF8Length)) {
        _ = try BuildKitSocketPath(
            path: "/" + String(repeating: "s", count: BuildKitSocketPath.maximumUTF8Length)
        )
    }
    #expect(throws: BuildKitEndpointError.unsupportedScheme) {
        _ = try BuildKitRemoteEndpoint(uri: "tcp://127.0.0.1:1234")
    }
}

@Test
func buildKitConfigurationRejectsInvalidIdentifiersAndPreservesTypedPaths() throws {
    #expect(throws: BuildKitVMIdentifierError.empty) {
        _ = try BuildKitVMIdentifier("")
    }
    #expect(throws: BuildKitVMIdentifierError.invalid) {
        _ = try BuildKitVMIdentifier("buildkit/guest")
    }
    #expect(throws: BuildKitVMIdentifierError.invalid) {
        _ = try BuildKitVMIdentifier("-buildkit")
    }

    let configuration = try makeConfiguration()
    #expect(configuration.architecture == .arm64)
    #expect(configuration.publicEndpoint == .unixSocket(configuration.publicSocket))
    #expect(configuration.stateDirectory.path == "/tmp/strudel-buildkit-state")
}

@Test
func buildKitBuildRequestKeepsDockerfileAndFrontendOptionsTyped() throws {
    let context = FileManager.default.temporaryDirectory
        .appendingPathComponent("strudel-buildkit-request-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: context, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: context) }

    let dockerfile = try BuildKitDockerfilePath("docker/Dockerfile.release")
    let request = try BuildKitBuildRequest(
        contextDirectory: context,
        image: ImageReference("example/app:latest"),
        dockerfile: dockerfile,
        buildArguments: ["VERSION": "1.2.3"],
        target: "runtime",
        noCache: true,
        cacheImports: ["type=local,src=/tmp/cache"],
        cacheExports: ["type=local,dest=/tmp/cache"]
    )
    #expect(request.dockerfile == dockerfile)
    #expect(request.buildArguments == ["VERSION": "1.2.3"])
    #expect(request.target == "runtime")
    #expect(request.noCache)
    #expect(request.cacheImports == ["type=local,src=/tmp/cache"])
    #expect(request.cacheExports == ["type=local,dest=/tmp/cache"])

    #expect(throws: BuildKitBuildRequestError.invalidDockerfilePath) {
        _ = try BuildKitDockerfilePath("../Dockerfile")
    }
    #expect(throws: BuildKitBuildRequestError.invalidDockerfilePath) {
        _ = try BuildKitDockerfilePath("/tmp/Dockerfile")
    }
}

@Test
func buildKitCacheRecordsDecodeBuildctlWireCases() throws {
    let legacy = try JSONDecoder().decode(
        BuildKitCacheRecord.self,
        from: Data(
            """
            {
              "ID":"cache-id",
              "Parents":["parent-id"],
              "Type":"regular",
              "Description":"layer",
              "InUse":false,
              "Shared":true,
              "Size":4096,
              "CreatedAt":"2026-01-01T00:00:00Z",
              "LastUsedAt":"2026-01-02T00:00:00Z",
              "UsageCount":2
            }
            """.utf8
        )
    )

    #expect(legacy.id == "cache-id")
    #expect(legacy.parents == ["parent-id"])
    #expect(legacy.sizeBytes == 4096)
    #expect(legacy.usageCount == 2)

    let encoded = try JSONEncoder().encode(legacy)
    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(object["id"] as? String == "cache-id")
    #expect(object["size"] as? Int == 4096)
}

@Test
func buildKitCachePruneRequestRejectsUnsafeStorageAndFilters() {
    #expect(throws: BuildKitCacheRequestError.negativeStorageLimit) {
        _ = try BuildKitCachePruneRequest(keepStorageBytes: -1)
    }
    #expect(throws: BuildKitCacheRequestError.invalidFilter) {
        _ = try BuildKitCachePruneRequest(filters: ["type": ["regular\0"]])
    }
}

@Test
func buildKitVMAllowsOnlyExplicitLifecycleTransitions() throws {
    let configuration = try makeConfiguration()
    var vm = try BuildKitVM(configuration: configuration)

    try vm.transition(to: .starting)
    try vm.transition(to: .running(configuration.publicEndpoint))
    #expect(vm.state == .running(configuration.publicEndpoint))

    #expect(throws: BuildKitStateTransitionError.invalidTransition(
        from: .running(configuration.publicEndpoint),
        to: .stopped
    )) {
        try vm.transition(to: .stopped)
    }

    try vm.transition(to: .stopping)
    try vm.transition(to: .stopped)
    #expect(vm.state == .stopped)
}

@Test
func unavailableBuildKitRuntimeFailsPreciselyAndNeverReportsRunning() async throws {
    let configuration = try makeConfiguration()
    let manager = try BuildKitManager(configuration: configuration)

    await #expect(throws: BuildKitError.runtimeUnavailable(
        .start,
        reason: .linuxBuildKitGuestNotProvisioned
    )) {
        try await manager.start()
    }

    #expect(await manager.lifecycleState() == .failed(.runtimeUnavailable(.linuxBuildKitGuestNotProvisioned)))
    await #expect(throws: BuildKitError.invalidOperation(
        .connect,
        state: .failed(.runtimeUnavailable(.linuxBuildKitGuestNotProvisioned))
    )) {
        try await manager.remoteEndpoint()
    }
}

@Test
func buildKitManagerStartsAndStopsGuestAndBridgeAsOneLifecycle() async throws {
    let configuration = try makeConfiguration()
    let guestEndpoint = BuildKitRemoteEndpoint(
        unixSocket: try BuildKitSocketPath(path: "/tmp/strudel-buildkit-guest.sock")
    )
    let guest = BuildKitGuest(identifier: configuration.identifier, endpoint: guestEndpoint)
    let runtime = RecordingGuestRuntime(guest: guest)
    let bridge = RecordingTransportBridge(
        handle: BuildKitTransportBridgeHandle(
            listeningAt: configuration.publicEndpoint,
            upstream: guestEndpoint
        )
    )
    let manager = try BuildKitManager(
        configuration: configuration,
        runtime: runtime,
        bridge: bridge
    )

    try await manager.start()
    #expect(await manager.lifecycleState() == .running(configuration.publicEndpoint))
    #expect(try await manager.remoteEndpoint() == configuration.publicEndpoint)
    #expect(await runtime.startCount == 1)
    #expect(await bridge.startCount == 1)
    #expect(await bridge.lastListeningEndpoint == configuration.publicEndpoint)
    #expect(await bridge.lastUpstreamEndpoint == guestEndpoint)

    try await manager.stop()
    #expect(await manager.lifecycleState() == .stopped)
    #expect(await runtime.stopCount == 1)
    #expect(await bridge.stopCount == 1)
}

@Test
func buildKitBridgeFailureCleansUpGuestAndLeavesFailedState() async throws {
    let configuration = try makeConfiguration()
    let guest = BuildKitGuest(
        identifier: configuration.identifier,
        endpoint: .unixSocket(try BuildKitSocketPath(path: "/tmp/strudel-buildkit-guest.sock"))
    )
    let runtime = RecordingGuestRuntime(guest: guest)
    let bridge = FailingTransportBridge()
    let manager = try BuildKitManager(
        configuration: configuration,
        runtime: runtime,
        bridge: bridge
    )

    await #expect(throws: BuildKitError.transportUnavailable(.forwardingBridgeNotProvisioned)) {
        try await manager.start()
    }
    #expect(await manager.lifecycleState() == .failed(.transportUnavailable(.forwardingBridgeNotProvisioned)))
    #expect(await runtime.startCount == 1)
    #expect(await runtime.stopCount == 1)
}

@Test
func unixBuildKitBridgeCreatesAndRemovesA0600HostSocket() async throws {
    let root = URL(fileURLWithPath: "/tmp/strudel-buildkit-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }

    let listening = try BuildKitSocketPath(
        path: root.appendingPathComponent("public.sock").path
    )
    let upstream = try BuildKitSocketPath(
        path: root.appendingPathComponent("guest.sock").path
    )
    let bridge = UnixSocketBuildKitTransportBridge()
    let handle = try await bridge.startForwarding(
        from: .unixSocket(listening),
        to: .unixSocket(upstream)
    )
    #expect(FileManager.default.fileExists(atPath: listening.path))
    let mode = try FileManager.default.attributesOfItem(atPath: listening.path)[.posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o600)

    try await bridge.stopForwarding(handle)
    #expect(!FileManager.default.fileExists(atPath: listening.path))
}

@Test
func buildRequestIsTypedAndRunningManagerRefusesUnintegratedBuildExecution() async throws {
    let configuration = try makeConfiguration()
    let guestEndpoint = BuildKitRemoteEndpoint(
        unixSocket: try BuildKitSocketPath(path: "/tmp/strudel-buildkit-guest.sock")
    )
    let guest = BuildKitGuest(identifier: configuration.identifier, endpoint: guestEndpoint)
    let manager = try BuildKitManager(
        configuration: configuration,
        runtime: RecordingGuestRuntime(guest: guest),
        bridge: RecordingTransportBridge(
            handle: BuildKitTransportBridgeHandle(
                listeningAt: configuration.publicEndpoint,
                upstream: guestEndpoint
            )
        )
    )
    try await manager.start()

    let context = FileManager.default.temporaryDirectory
        .appendingPathComponent("strudel-buildkit-context-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: context, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: context) }

    let request = try BuildKitBuildRequest(
        contextDirectory: context,
        image: ImageReference("example/buildkit-test:latest")
    )
    await #expect(throws: BuildKitError.buildUnavailable(.engineBuildIntegrationPending)) {
        try await manager.build(request)
    }
}

@Test
func buildKitManagerForwardsCacheInspectionAndPruneToRunningGuest() async throws {
    let configuration = try makeConfiguration()
    let guestEndpoint = BuildKitRemoteEndpoint(
        unixSocket: try BuildKitSocketPath(path: "/tmp/strudel-buildkit-guest.sock")
    )
    let guest = BuildKitGuest(identifier: configuration.identifier, endpoint: guestEndpoint)
    let runtime = RecordingGuestRuntime(guest: guest)
    let manager = try BuildKitManager(
        configuration: configuration,
        runtime: runtime,
        bridge: RecordingTransportBridge(
            handle: BuildKitTransportBridgeHandle(
                listeningAt: configuration.publicEndpoint,
                upstream: guestEndpoint
            )
        )
    )
    try await manager.start()

    let records = try await manager.cacheDiskUsage()
    #expect(records.count == 1)
    #expect(records[0].id == "cache-record")

    let request = try BuildKitCachePruneRequest(all: true, keepStorageBytes: 4_096)
    let result = try await manager.pruneCache(request)
    #expect(result.deletedCacheIDs == ["cache-record"])
    #expect(result.spaceReclaimedBytes == 4_096)
    #expect(await runtime.cacheUsageCount == 1)
    #expect(await runtime.pruneCount == 1)
    #expect(await runtime.lastPruneRequest == request)
}

private func makeConfiguration() throws -> BuildKitConfiguration {
    BuildKitConfiguration(
        identifier: try BuildKitVMIdentifier("strudel-buildkit"),
        publicSocket: try BuildKitSocketPath(path: "/tmp/strudel-buildkit.sock"),
        stateDirectory: try BuildKitStateDirectory(path: "/tmp/strudel-buildkit-state")
    )
}

private actor RecordingGuestRuntime: BuildKitGuestRuntime {
    let guest: BuildKitGuest
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var cacheUsageCount = 0
    private(set) var pruneCount = 0
    private(set) var lastPruneRequest: BuildKitCachePruneRequest?

    init(guest: BuildKitGuest) {
        self.guest = guest
    }

    func start(configuration: BuildKitConfiguration) async throws -> BuildKitGuest {
        #expect(configuration.identifier == guest.identifier)
        startCount += 1
        return guest
    }

    func stop(_ guest: BuildKitGuest) async throws {
        #expect(guest == self.guest)
        stopCount += 1
    }

    func diskUsage(configuration: BuildKitConfiguration) async throws -> [BuildKitCacheRecord] {
        #expect(configuration.identifier == guest.identifier)
        cacheUsageCount += 1
        return [BuildKitCacheRecord(
            id: "cache-record",
            type: "regular",
            description: "test cache",
            inUse: false,
            shared: false,
            sizeBytes: 4_096,
            createdAt: "2026-01-01T00:00:00Z",
            usageCount: 1
        )]
    }

    func prune(
        _ request: BuildKitCachePruneRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitCachePruneResult {
        #expect(configuration.identifier == guest.identifier)
        pruneCount += 1
        lastPruneRequest = request
        return BuildKitCachePruneResult(
            deletedCacheIDs: ["cache-record"],
            spaceReclaimedBytes: 4_096
        )
    }
}

private actor RecordingTransportBridge: BuildKitTransportBridge {
    let handle: BuildKitTransportBridgeHandle
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var lastListeningEndpoint: BuildKitRemoteEndpoint?
    private(set) var lastUpstreamEndpoint: BuildKitRemoteEndpoint?

    init(handle: BuildKitTransportBridgeHandle) {
        self.handle = handle
    }

    func startForwarding(
        from listeningEndpoint: BuildKitRemoteEndpoint,
        to upstreamEndpoint: BuildKitRemoteEndpoint
    ) async throws -> BuildKitTransportBridgeHandle {
        startCount += 1
        lastListeningEndpoint = listeningEndpoint
        lastUpstreamEndpoint = upstreamEndpoint
        return handle
    }

    func stopForwarding(_ handle: BuildKitTransportBridgeHandle) async throws {
        #expect(handle == self.handle)
        stopCount += 1
    }
}

private struct FailingTransportBridge: BuildKitTransportBridge {
    func startForwarding(
        from listeningEndpoint: BuildKitRemoteEndpoint,
        to upstreamEndpoint: BuildKitRemoteEndpoint
    ) async throws -> BuildKitTransportBridgeHandle {
        _ = listeningEndpoint
        _ = upstreamEndpoint
        throw BuildKitError.transportUnavailable(.forwardingBridgeNotProvisioned)
    }

    func stopForwarding(_ handle: BuildKitTransportBridgeHandle) async throws {
        _ = handle
    }
}
