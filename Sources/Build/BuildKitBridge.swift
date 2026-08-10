import Foundation

/// The guest endpoint is kept distinct from the host-facing socket. A VM
/// adapter may expose the guest's BuildKit socket through a different native
/// mechanism later, while the bridge remains responsible for a transparent
/// bidirectional byte stream.
public struct BuildKitGuest: Equatable, Sendable {
    public let identifier: BuildKitVMIdentifier
    public let endpoint: BuildKitRemoteEndpoint

    public init(identifier: BuildKitVMIdentifier, endpoint: BuildKitRemoteEndpoint) {
        self.identifier = identifier
        self.endpoint = endpoint
    }
}

public struct BuildKitTransportBridgeHandle: Equatable, Sendable {
    public let listeningAt: BuildKitRemoteEndpoint
    public let upstream: BuildKitRemoteEndpoint

    public init(
        listeningAt: BuildKitRemoteEndpoint,
        upstream: BuildKitRemoteEndpoint
    ) {
        self.listeningAt = listeningAt
        self.upstream = upstream
    }
}

/// Forwards the BuildKit remote protocol without decoding or reimplementing
/// gRPC/LLB. The implementation owns the host Unix listener and must preserve
/// bidirectional stream ordering, half-close, and connection failure semantics.
/// This is the seam that a later Docker Engine build handler can use without
/// taking ownership of BuildKit's protocol or solver.
public protocol BuildKitTransportBridge: Sendable {
    func startForwarding(
        from listeningEndpoint: BuildKitRemoteEndpoint,
        to upstreamEndpoint: BuildKitRemoteEndpoint
    ) async throws -> BuildKitTransportBridgeHandle

    func stopForwarding(_ handle: BuildKitTransportBridgeHandle) async throws
}

/// Guest lifecycle is separate from transport lifecycle. A real adapter will
/// create the Linux arm64 BuildKit guest, wait for buildkitd readiness, and
/// return the endpoint that the bridge should forward to.
public protocol BuildKitGuestRuntime: Sendable {
    func start(configuration: BuildKitConfiguration) async throws -> BuildKitGuest
    func stop(_ guest: BuildKitGuest) async throws
}

/// Explicit capability boundary used until a signed/provisioned Linux
/// BuildKit VM runtime is available on the host.
public struct UnavailableBuildKitGuestRuntime: BuildKitGuestRuntime, Sendable {
    public let reason: BuildKitRuntimeUnavailableReason

    public init(
        reason: BuildKitRuntimeUnavailableReason = .linuxBuildKitGuestNotProvisioned
    ) {
        self.reason = reason
    }

    public func start(configuration: BuildKitConfiguration) async throws -> BuildKitGuest {
        _ = configuration
        throw BuildKitError.runtimeUnavailable(.start, reason: reason)
    }

    public func stop(_ guest: BuildKitGuest) async throws {
        _ = guest
        throw BuildKitError.runtimeUnavailable(.stop, reason: reason)
    }
}

/// Explicit capability boundary used until the host-side Unix listener and
/// guest forwarding implementation are provisioned.
public struct UnavailableBuildKitTransportBridge: BuildKitTransportBridge, Sendable {
    public let reason: BuildKitTransportUnavailableReason

    public init(
        reason: BuildKitTransportUnavailableReason = .forwardingBridgeNotProvisioned
    ) {
        self.reason = reason
    }

    public func startForwarding(
        from listeningEndpoint: BuildKitRemoteEndpoint,
        to upstreamEndpoint: BuildKitRemoteEndpoint
    ) async throws -> BuildKitTransportBridgeHandle {
        _ = listeningEndpoint
        _ = upstreamEndpoint
        throw BuildKitError.transportUnavailable(reason)
    }

    public func stopForwarding(_ handle: BuildKitTransportBridgeHandle) async throws {
        _ = handle
        throw BuildKitError.transportUnavailable(reason)
    }
}
