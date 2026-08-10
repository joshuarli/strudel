import EngineModel
import Foundation
import Network
import Networking
import Testing

@Test
func networkServiceResolverReturnsContainerNamesAndAliasesInAddressOrder() throws {
    let subnet = try IPv4Subnet(cidr: "10.24.0.0/29")
    var network = try NetworkRecord(
        id: NetworkID("network-1"),
        name: try NetworkName("development"),
        subnet: subnet
    )
    try network.attach(
        NetworkAttachment(
            containerID: ContainerID("web"),
            containerName: try ContainerName("web"),
            aliases: [try NetworkName("frontend")],
            ipv4Address: try IPv4Address("10.24.0.3")
        )
    )
    try network.attach(
        NetworkAttachment(
            containerID: ContainerID("web-second"),
            containerName: try ContainerName("web-second"),
            aliases: [try NetworkName("frontend")],
            ipv4Address: try IPv4Address("10.24.0.2")
        )
    )

    let resolver = NetworkServiceResolver(network: network)
    #expect(resolver.resolve(try NetworkName("web")) == [try IPv4Address("10.24.0.3")])
    #expect(resolver.resolve(try NetworkName("frontend")) == [
        try IPv4Address("10.24.0.2"),
        try IPv4Address("10.24.0.3"),
    ])
}

@Test
func portForwarderRejectsUDPBeforeAttemptingToActivateAListener() async throws {
    let forwarder = PortForwarder()
    await #expect(throws: PortForwarderError.unsupportedTransport(.udp)) {
        try await forwarder.publish(
            PublishedPort(hostPort: 8080, containerPort: 80, transport: .udp),
            to: try IPv4Address("10.24.0.2")
        )
    }
}

@Test
func portForwarderRelaysLoopbackTCPToItsTypedDestination() async throws {
    let echoServer = try await LocalEchoServer.start()
    defer { echoServer.stop() }

    let forwarder = PortForwarder()
    let published = try await forwarder.publish(
        PublishedPort(hostPort: 0, containerPort: echoServer.port),
        to: try IPv4Address("127.0.0.1")
    )
    defer { Task { await forwarder.unpublish(published) } }

    let reply = try await TCPTestClient.exchange(
        with: published.hostPort,
        payload: Data("hello through strudel".utf8)
    )
    #expect(reply == Data("hello through strudel".utf8))
}

private final class LocalEchoServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "dev.strudel.tests.echo-server")

    private init(listener: NWListener) {
        self.listener = listener
    }

    static func start() async throws -> LocalEchoServer {
        let listener = try NWListener(using: .tcp, on: .any)
        let server = LocalEchoServer(listener: listener)
        listener.newConnectionHandler = { connection in
            connection.start(queue: server.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, error in
                guard error == nil else {
                    connection.cancel()
                    return
                }
                connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        try await server.startAwaitingReady()
        return server
    }

    var port: UInt16 { listener.port!.rawValue }
    func stop() { listener.cancel() }

    private func startAwaitingReady() async throws {
        let readiness = TestContinuation<Void>()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: readiness.succeed(())
            case .failed(let error): readiness.fail(error)
            case .cancelled: readiness.fail(TestTCPError.cancelled)
            default: break
            }
        }
        listener.start(queue: queue)
        _ = try await readiness.value()
    }
}

private enum TCPTestClient {
    static func exchange(with port: UInt16, payload: Data) async throws -> Data {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let result = TestContinuation<Data>()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(content: payload, completion: .contentProcessed { error in
                    guard error == nil else {
                        result.fail(error!)
                        return
                    }
                    connection.receive(minimumIncompleteLength: payload.count, maximumLength: payload.count) { data, _, _, error in
                        if let error {
                            result.fail(error)
                        } else if let data {
                            result.succeed(data)
                        } else {
                            result.fail(TestTCPError.emptyResponse)
                        }
                    }
                })
            case .failed(let error):
                result.fail(error)
            case .cancelled:
                result.fail(TestTCPError.cancelled)
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue(label: "dev.strudel.tests.tcp-client"))
        defer { connection.cancel() }
        return try await result.value()
    }
}

private enum TestTCPError: Error {
    case cancelled
    case emptyResponse
}

private final class TestContinuation<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?

    func value() async throws -> Value {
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

    func succeed(_ value: Value) { complete(.success(value)) }
    func fail(_ error: Error) { complete(.failure(error)) }

    private func complete(_ result: Result<Value, Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard self.result == nil else { return }
        self.result = result
        continuation?.resume(with: result)
        continuation = nil
    }
}
