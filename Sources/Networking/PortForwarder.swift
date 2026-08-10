import EngineModel
import Foundation
import Network

/// Owns loopback-only TCP listeners that relay to reachable guest addresses.
/// The listener binds exclusively to `127.0.0.1`, matching M4's published
/// port contract without exposing the Docker daemon's workloads on a LAN.
///
/// The forwarding primitive is intentionally usable without vmnet; the
/// destination is only meaningful once a runtime data plane makes it reachable.
/// DO NOT REMOVE: this is the preserved host-side seam for that future backend.
public actor PortForwarder {
    private let queue = DispatchQueue(label: "dev.strudel.port-forwarder")
    private var listeners: [PublishedPort: NWListener] = [:]
    private var relayRegistries: [PublishedPort: TCPRelayRegistry] = [:]
    private var reservations: Set<PublishedPort> = []

    public init() {}

    deinit {
        for listener in listeners.values {
            listener.cancel()
        }
        for registry in relayRegistries.values {
            registry.stopAll()
        }
    }

    /// Publishes a TCP listener and returns the resolved host port. A requested
    /// port of zero asks the OS to choose an ephemeral port, just as Docker's
    /// `-p 0:PORT` does.
    @discardableResult
    public func publish(_ requestedPort: PublishedPort, to address: EngineModel.IPv4Address) async throws -> PublishedPort {
        guard requestedPort.transport == .tcp else {
            throw PortForwarderError.unsupportedTransport(requestedPort.transport)
        }
        guard requestedPort.containerPort != 0 else {
            throw PortForwarderError.invalidContainerPort
        }
        guard !listeners.keys.contains(where: { $0.hostPort == requestedPort.hostPort && $0.transport == .tcp }),
              !reservations.contains(requestedPort) else {
            throw PortForwarderError.hostPortInUse(requestedPort.hostPort)
        }

        reservations.insert(requestedPort)
        defer { reservations.remove(requestedPort) }

        let endpointPort = requestedPort.hostPort == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: requestedPort.hostPort)!
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
        let listener = try NWListener(using: parameters, on: endpointPort)
        let destination = PortForwardingDestination(address: address, port: requestedPort.containerPort)
        let relayRegistry = TCPRelayRegistry()
        listener.newConnectionHandler = { connection in
            relayRegistry.accept(connection, forwardingTo: destination, on: self.queue)
        }
        try await listener.startAwaitingReady(on: queue)

        guard let boundPort = listener.port?.rawValue else {
            listener.cancel()
            throw PortForwarderError.listenerDidNotBind
        }
        let publishedPort = PublishedPort(
            hostPort: boundPort,
            containerPort: requestedPort.containerPort,
            transport: .tcp
        )
        guard listeners[publishedPort] == nil else {
            listener.cancel()
            throw PortForwarderError.hostPortInUse(boundPort)
        }
        listeners[publishedPort] = listener
        relayRegistries[publishedPort] = relayRegistry
        return publishedPort
    }

    public func unpublish(_ port: PublishedPort) {
        listeners.removeValue(forKey: port)?.cancel()
        relayRegistries.removeValue(forKey: port)?.stopAll()
    }

    public func stopAll() {
        for listener in listeners.values {
            listener.cancel()
        }
        listeners.removeAll()
        for registry in relayRegistries.values {
            registry.stopAll()
        }
        relayRegistries.removeAll()
    }
}

public enum PortForwarderError: Error, Equatable, Sendable {
    case unsupportedTransport(TransportProtocol)
    case invalidContainerPort
    case hostPortInUse(UInt16)
    case listenerDidNotBind
}

private struct PortForwardingDestination: Sendable {
    let address: EngineModel.IPv4Address
    let port: UInt16
}

/// A connection pair owns its callback lifecycle and closes both endpoints as
/// soon as either half fails or reaches EOF. `NWConnection` invokes callbacks
/// from its queue, so this small lock is the only shared mutable state.
private final class TCPRelay: @unchecked Sendable {
    private let client: NWConnection
    private let destination: PortForwardingDestination
    private let lock = NSLock()
    fileprivate let id = UUID()
    private let didClose: @Sendable (UUID) -> Void
    private var hasClosed = false
    private var guest: NWConnection?

    init(
        client: NWConnection,
        destination: PortForwardingDestination,
        didClose: @escaping @Sendable (UUID) -> Void
    ) {
        self.client = client
        self.destination = destination
        self.didClose = didClose
    }

    func start(on queue: DispatchQueue) {
        let guest = NWConnection(
            host: NWEndpoint.Host(destination.address.description),
            port: NWEndpoint.Port(rawValue: destination.port)!,
            using: .tcp
        )
        lock.lock()
        self.guest = guest
        lock.unlock()
        client.start(queue: queue)
        guest.start(queue: queue)
        forward(from: client, to: guest)
        forward(from: guest, to: client)
    }

    private func forward(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] content, _, complete, error in
            guard let self else { return }
            if let content, !content.isEmpty {
                destination.send(content: content, completion: .contentProcessed { [weak self] sendError in
                    if sendError != nil {
                        self?.close(source, destination)
                    }
                })
            }
            if complete || error != nil {
                self.close(source, destination)
            } else {
                self.forward(from: source, to: destination)
            }
        }
    }

    private func close(_ first: NWConnection, _ second: NWConnection) {
        lock.lock()
        defer { lock.unlock() }
        guard !hasClosed else { return }
        hasClosed = true
        first.cancel()
        second.cancel()
        didClose(id)
    }

    func cancel() {
        lock.lock()
        let guest = guest
        lock.unlock()
        close(client, guest ?? client)
    }
}

/// Listeners retain accepted relays until either side closes. A registry is
/// scoped to its listener so unpublishing a port deterministically tears down
/// both the accept socket and every in-flight connection.
private final class TCPRelayRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var relays: [UUID: TCPRelay] = [:]

    func accept(_ client: NWConnection, forwardingTo destination: PortForwardingDestination, on queue: DispatchQueue) {
        let relay = TCPRelay(client: client, destination: destination) { [weak self] id in
            self?.remove(id)
        }
        lock.lock()
        relays[relay.id] = relay
        lock.unlock()
        relay.start(on: queue)
    }

    func stopAll() {
        lock.lock()
        let activeRelays = Array(relays.values)
        relays.removeAll()
        lock.unlock()
        for relay in activeRelays {
            relay.cancel()
        }
    }

    private func remove(_ id: UUID) {
        lock.lock()
        relays.removeValue(forKey: id)
        lock.unlock()
    }
}

private extension NWListener {
    func startAwaitingReady(on queue: DispatchQueue) async throws {
        let readiness = ListenerReadiness()
        stateUpdateHandler = { state in
            switch state {
            case .ready:
                readiness.succeed()
            case .failed(let error):
                readiness.fail(error)
            case .cancelled:
                readiness.fail(PortForwarderError.listenerDidNotBind)
            default:
                break
            }
        }
        start(queue: queue)
        try await readiness.wait()
    }
}

private final class ListenerReadiness: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func wait() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func succeed() { complete(.success(())) }
    func fail(_ error: Error) { complete(.failure(error)) }

    private func complete(_ result: Result<Void, Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard self.result == nil else { return }
        self.result = result
        continuation?.resume(with: result)
        continuation = nil
    }
}
