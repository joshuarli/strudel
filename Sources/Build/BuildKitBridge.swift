import Darwin
import Foundation
import StrudelSystem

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

public struct BuildKitTransportBridgeHandle: Hashable, Sendable {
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

/// A byte-preserving Unix-domain proxy for BuildKit's remote gRPC endpoint.
/// It never parses HTTP/2 or gRPC frames: each accepted stream is relayed in
/// both directions until either peer closes. The guest-side endpoint is still
/// supplied by the guest runtime; this adapter only owns the host listener.
public actor UnixSocketBuildKitTransportBridge: BuildKitTransportBridge {
    private struct Listener: Sendable {
        let descriptor: Int32
        let task: Task<Void, Never>
    }

    private var listeners: [BuildKitTransportBridgeHandle: Listener] = [:]

    public init() {}

    public func startForwarding(
        from listeningEndpoint: BuildKitRemoteEndpoint,
        to upstreamEndpoint: BuildKitRemoteEndpoint
    ) async throws -> BuildKitTransportBridgeHandle {
        let listeningPath = listeningEndpoint.socketPath
        let upstreamPath = upstreamEndpoint.socketPath
        let handle = BuildKitTransportBridgeHandle(
            listeningAt: listeningEndpoint,
            upstream: upstreamEndpoint
        )
        guard listeners[handle] == nil else {
            throw BuildKitTransportBridgeError.alreadyListening(listeningPath)
        }
        // A daemon crash can leave the pathname behind even though no relay
        // owns the descriptor. Remove only this adapter's documented endpoint
        // before binding; active listeners are tracked in `listeners` and are
        // rejected above within this process.
        try? FileManager.default.removeItem(at: listeningPath.url)
        let descriptor = unsafe listeningPath.path.withCString { path in
            unsafe strudel_unix_socket_listen(path, 0o600)
        }
        guard descriptor >= 0 else {
            throw BuildKitTransportBridgeError.listenFailed(listeningPath)
        }

        let task = Task.detached(priority: .userInitiated) {
            while !Task.isCancelled {
                let client = unsafe strudel_unix_socket_accept(descriptor)
                guard client >= 0 else { break }
                Task.detached(priority: .userInitiated) {
                    await Self.relay(client: client, upstreamPath: upstreamPath.path)
                }
            }
        }
        listeners[handle] = Listener(descriptor: descriptor, task: task)
        return handle
    }

    public func stopForwarding(_ handle: BuildKitTransportBridgeHandle) async throws {
        guard let listener = listeners.removeValue(forKey: handle) else {
            throw BuildKitTransportBridgeError.notListening(handle.listeningAt.socketPath)
        }
        listener.task.cancel()
        _ = unsafe strudel_socket_close(listener.descriptor)
        try? FileManager.default.removeItem(at: handle.listeningAt.socketPath.url)
    }

    private static func relay(client: Int32, upstreamPath: String) async {
        let upstream = unsafe upstreamPath.withCString { path in
            unsafe strudel_unix_socket_connect(path)
        }
        guard upstream >= 0 else {
            _ = unsafe strudel_socket_close(client)
            return
        }

        let clientToUpstream = Task.detached {
            Self.copy(from: client, to: upstream)
        }
        let upstreamToClient = Task.detached {
            Self.copy(from: upstream, to: client)
        }
        _ = await clientToUpstream.value
        _ = await upstreamToClient.value
        _ = unsafe strudel_socket_close(client)
        _ = unsafe strudel_socket_close(upstream)
    }

    private static func copy(from source: Int32, to destination: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = unsafe buffer.withUnsafeMutableBytes { bytes in
                unsafe strudel_socket_read(source, bytes.baseAddress, bytes.count)
            }
            guard count > 0 else { break }
            var offset = 0
            while offset < count {
                let written = unsafe buffer.withUnsafeBytes { bytes in
                    unsafe strudel_socket_write(
                        destination,
                        bytes.baseAddress?.advanced(by: offset),
                        count - offset
                    )
                }
                guard written > 0 else { return }
                offset += Int(written)
            }
        }
        _ = unsafe strudel_socket_shutdown(destination, SHUT_WR)
    }
}

public enum BuildKitTransportBridgeError: Error, Equatable, Sendable {
    case listenFailed(BuildKitSocketPath)
    case alreadyListening(BuildKitSocketPath)
    case notListening(BuildKitSocketPath)
}

/// Guest lifecycle is separate from transport lifecycle. A real adapter will
/// create the Linux arm64 BuildKit guest, wait for buildkitd readiness, and
/// return the endpoint that the bridge should forward to.
public protocol BuildKitGuestRuntime: Sendable {
    func start(configuration: BuildKitConfiguration) async throws -> BuildKitGuest
    func stop(_ guest: BuildKitGuest) async throws
    func build(
        _ request: BuildKitBuildRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitBuildResult
    func discard(_ result: BuildKitBuildResult) async throws
    func diskUsage(configuration: BuildKitConfiguration) async throws -> [BuildKitCacheRecord]
    func prune(
        _ request: BuildKitCachePruneRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitCachePruneResult
}

public extension BuildKitGuestRuntime {
    func build(
        _ request: BuildKitBuildRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitBuildResult {
        _ = request
        _ = configuration
        throw BuildKitError.buildUnavailable(.engineBuildIntegrationPending)
    }

    func discard(_ result: BuildKitBuildResult) async throws {
        _ = result
    }

    func diskUsage(configuration: BuildKitConfiguration) async throws -> [BuildKitCacheRecord] {
        _ = configuration
        throw BuildKitError.cacheUnavailable(.diskUsage)
    }

    func prune(
        _ request: BuildKitCachePruneRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitCachePruneResult {
        _ = request
        _ = configuration
        throw BuildKitError.cacheUnavailable(.prune)
    }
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
