import EngineModel
import Foundation

/// Owns the specialized BuildKit guest and its host-side remote endpoint.
///
/// The manager deliberately has no Dockerfile parser, solver, or image-store
/// implementation. M7's responsibility is to make the guest/transport
/// lifecycle a typed boundary so those later Engine API integrations can use a
/// real BuildKit endpoint and cannot accidentally report a successful build
/// while the guest is unavailable.
public actor BuildKitManager {
    private let configuration: BuildKitConfiguration
    private let runtime: any BuildKitGuestRuntime
    private let bridge: any BuildKitTransportBridge
    private var vm: BuildKitVM
    private var guest: BuildKitGuest?
    private var bridgeHandle: BuildKitTransportBridgeHandle?

    public init(
        configuration: BuildKitConfiguration,
        runtime: any BuildKitGuestRuntime = UnavailableBuildKitGuestRuntime(),
        bridge: any BuildKitTransportBridge = UnavailableBuildKitTransportBridge()
    ) throws {
        self.configuration = configuration
        self.runtime = runtime
        self.bridge = bridge
        self.vm = try BuildKitVM(configuration: configuration)
    }

    public func lifecycleState() -> BuildKitVMState {
        vm.state
    }

    /// The endpoint is advertised only after both the guest and forwarding
    /// listener are ready. Callers therefore cannot hand Buildx a socket that
    /// the manager has not successfully established.
    public func remoteEndpoint() throws -> BuildKitRemoteEndpoint {
        guard case .running(let endpoint) = vm.state else {
            throw BuildKitError.invalidOperation(.connect, state: vm.state)
        }
        return endpoint
    }

    public func start() async throws {
        guard vm.state == .stopped || (isFailed(vm.state) && guest == nil && bridgeHandle == nil) else {
            throw BuildKitError.invalidOperation(.start, state: vm.state)
        }

        try vm.transition(to: .starting)

        var startedGuest: BuildKitGuest?
        var startedBridge: BuildKitTransportBridgeHandle?
        do {
            let newGuest = try await runtime.start(configuration: configuration)
            startedGuest = newGuest
            guard newGuest.identifier == configuration.identifier else {
                throw BuildKitError.runtimeReturnedUnexpectedGuest(
                    expected: configuration.identifier,
                    actual: newGuest.identifier
                )
            }

            let newBridge = try await bridge.startForwarding(
                from: configuration.publicEndpoint,
                to: newGuest.endpoint
            )
            startedBridge = newBridge
            guard newBridge.listeningAt == configuration.publicEndpoint,
                  newBridge.upstream == newGuest.endpoint else {
                throw BuildKitError.bridgeReturnedUnexpectedEndpoints
            }

            guest = newGuest
            bridgeHandle = newBridge
            try vm.transition(to: .running(configuration.publicEndpoint))
        } catch {
            if let bridgeHandleToStop = startedBridge {
                do {
                    try await bridge.stopForwarding(bridgeHandleToStop)
                    startedBridge = nil
                } catch {
                    // Retain the handle below so a later stop can retry the
                    // bridge cleanup instead of claiming a stopped guest.
                }
            }
            if let guestToStop = startedGuest {
                do {
                    try await runtime.stop(guestToStop)
                    startedGuest = nil
                } catch {
                    // Retain the guest below for the same retry guarantee.
                }
            }
            guest = startedGuest
            bridgeHandle = startedBridge
            try markFailed(after: error)
            throw error
        }
    }

    public func stop() async throws {
        if isFailed(vm.state) && guest == nil && bridgeHandle == nil {
            try vm.transition(to: .stopped)
            return
        }
        guard isRunning(vm.state) || isFailed(vm.state) else {
            throw BuildKitError.invalidOperation(.stop, state: vm.state)
        }

        if vm.state != .stopping {
            try vm.transition(to: .stopping)
        }

        var firstFailure: Error?
        if let bridgeHandle {
            do {
                try await bridge.stopForwarding(bridgeHandle)
                self.bridgeHandle = nil
            } catch {
                firstFailure = error
            }
        }
        if let guest {
            do {
                try await runtime.stop(guest)
                self.guest = nil
            } catch {
                if firstFailure == nil {
                    firstFailure = error
                }
            }
        }

        if let firstFailure {
            try markFailed(after: firstFailure)
            throw firstFailure
        }
        try vm.transition(to: .stopped)
    }

    public func startIfNeeded() async throws {
        switch vm.state {
        case .running:
            return
        case .stopped, .failed:
            // A failed start may have left a guest or relay that was not
            // cleanly reclaimed. `start` retries only when its ownership is
            // empty; otherwise it preserves the failed state for `stop` to
            // finish the cleanup rather than creating a second guest.
            try await start()
        default:
            throw BuildKitError.invalidOperation(.start, state: vm.state)
        }
    }

    /// Runs a validated Engine build request through the active guest and
    /// returns its file-backed OCI result. Importing that result remains an
    /// Engine image-store concern, keeping BuildKit's solver out of Swift.
    public func build(context: URL, tag: ImageReference) async throws -> BuildKitBuildResult {
        let request = try BuildKitBuildRequest(contextDirectory: context, image: tag)
        return try await build(request)
    }

    public func build(_ request: BuildKitBuildRequest) async throws -> BuildKitBuildResult {
        guard case .running = vm.state else {
            throw BuildKitError.invalidOperation(.build, state: vm.state)
        }
        try request.validateContextExists()
        let result = try await runtime.build(request, configuration: configuration)
        guard result.image == request.image.canonicalDockerReference() else {
            throw BuildKitError.buildResultReferenceMismatch(
                expected: request.image.canonicalDockerReference(),
                actual: result.image
            )
        }
        return result
    }

    public func discard(_ result: BuildKitBuildResult) async throws {
        try await runtime.discard(result)
    }

    /// Returns BuildKit's content-addressed cache records without exposing
    /// the guest filesystem layout to the Engine API.
    public func cacheDiskUsage() async throws -> [BuildKitCacheRecord] {
        guard case .running = vm.state else {
            throw BuildKitError.invalidOperation(.cacheDiskUsage, state: vm.state)
        }
        return try await runtime.diskUsage(configuration: configuration)
    }

    /// Applies Docker builder-prune policy inside the BuildKit guest. The
    /// manager owns the guest boundary; BuildKit remains the authority on
    /// cache reachability and reclaimable bytes.
    public func pruneCache(
        _ request: BuildKitCachePruneRequest
    ) async throws -> BuildKitCachePruneResult {
        guard case .running = vm.state else {
            throw BuildKitError.invalidOperation(.cachePrune, state: vm.state)
        }
        return try await runtime.prune(request, configuration: configuration)
    }

    private func markFailed(after error: Error) throws {
        let failure: BuildKitVMFailure
        switch error {
        case BuildKitError.runtimeUnavailable(_, let reason):
            failure = .runtimeUnavailable(reason)
        case BuildKitError.transportUnavailable(let reason):
            failure = .transportUnavailable(reason)
        default:
            failure = .runtimeFailure
        }
        try vm.transition(to: .failed(failure))
    }

    private func isFailed(_ state: BuildKitVMState) -> Bool {
        if case .failed = state {
            return true
        }
        return false
    }

    private func isRunning(_ state: BuildKitVMState) -> Bool {
        if case .running = state {
            return true
        }
        return false
    }
}
