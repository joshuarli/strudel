import EngineAPI
import EngineModel
import Foundation
import Images
import Runtime

/// The M2 Docker semantic layer. It translates typed Engine API DTOs to the
/// lifecycle and image services; no route handler reaches into native runtime
/// objects directly.
public actor DockerEngine {
    private let images: EngineImageStore
    private let containers: EngineContainerManager

    public init(images: EngineImageStore, runtime: any Runtime) {
        self.images = images
        self.containers = EngineContainerManager(runtime: runtime)
    }

    public func pull(image rawReference: String, tag: String?) async throws -> DockerImagePullProgress {
        let requested = ImageReference(Self.apply(tag: tag, to: rawReference))
        let image = try await images.pull(requested)
        return DockerImagePullProgress(status: "Pull complete", id: image.reference.rawValue)
    }

    public func create(_ request: DockerContainerCreateRequest, requestedName: String?) async throws -> DockerContainerCreateResponse {
        let image = ImageReference(request.image).canonicalDockerReference()
        guard try await images.image(for: image) != nil else {
            throw DockerEngineError.imageNotFound(image)
        }
        let command = (request.entrypoint ?? []) + (request.command ?? [])
        guard !command.isEmpty else {
            throw DockerEngineError.commandRequired(image)
        }
        let id = ContainerID(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        let name = try ContainerName(requestedName ?? "strudel-\(id.rawValue.prefix(12))")
        let record = try await containers.create(id: id, name: name, image: image, command: command)
        return DockerContainerCreateResponse(id: record.id.rawValue)
    }

    public func start(_ identifier: String) async throws {
        _ = try await containers.start(try await selector(for: identifier))
    }

    public func stop(_ identifier: String) async throws {
        _ = try await containers.stop(try await selector(for: identifier))
    }

    public func remove(_ identifier: String, force: Bool) async throws {
        try await containers.remove(try await selector(for: identifier), force: force)
    }

    /// Implements Docker's non-TTY attach stream over an already upgraded
    /// connection. M2 uses it for `docker run`; M3 extends the same session
    /// with incremental output, stdin, TTY, and resize support.
    public func attach(_ identifier: String, connection: HTTPConnection) async -> HTTPResponse? {
        let selector: ContainerSelector
        do {
            selector = try await self.selector(for: identifier)
        } catch {
            return dockerResponse(for: error)
        }

        do {
            try connection.write(Data(Self.attachUpgrade.utf8))
            let output = try await containers.output(for: selector)
            if !output.stdout.isEmpty {
                try connection.write(DockerLogFrame(stream: .stdout, payload: output.stdout).encoded())
            }
            if !output.stderr.isEmpty {
                try connection.write(DockerLogFrame(stream: .stderr, payload: output.stderr).encoded())
            }
        } catch {
            // Once the HTTP upgrade is acknowledged, a Docker client expects
            // a raw stream. Closing it is the only valid failure signal; a
            // second HTTP response would corrupt that stream.
        }
        return nil
    }

    public func wait(_ identifier: String) async throws -> DockerContainerWaitResponse {
        let selector = try await selector(for: identifier)
        let output = try await containers.output(for: selector)
        return DockerContainerWaitResponse(statusCode: output.exitCode)
    }

    /// Acknowledge Docker's `/wait` request before the container exits. The
    /// Docker client deliberately waits for these headers before it calls
    /// `/start`, which prevents a create → wait → start deadlock.
    public func streamWait(_ identifier: String, connection: HTTPConnection) async -> HTTPResponse? {
        let selector: ContainerSelector
        do {
            selector = try await self.selector(for: identifier)
        } catch {
            return dockerResponse(for: error)
        }

        do {
            try connection.write(Data(Self.waitResponseHeader.utf8))
            let output = try await containers.output(for: selector)
            let body = try JSONEncoder().encode(DockerContainerWaitResponse(statusCode: output.exitCode))
            try connection.write(Self.chunk(body))
            try connection.write(Data("0\r\n\r\n".utf8))
        } catch {
            // `/wait` has already acknowledged its headers. As with an
            // upgraded attach stream, terminate the connection instead of
            // appending an invalid second HTTP envelope.
        }
        return nil
    }

    public func inspect(_ identifier: String) async throws -> DockerContainerInspection {
        let selector = try await selector(for: identifier)
        let record = try await containers.inspect(selector)
        return inspection(from: record)
    }

    public func list(includeStopped: Bool) async -> [DockerContainerSummary] {
        (await containers.list(includeStopped: includeStopped)).map(summary(from:))
    }

    private func selector(for identifier: String) async throws -> ContainerSelector {
        try await containers.selector(matching: identifier)
    }

    private func summary(from record: ContainerRecord) -> DockerContainerSummary {
        DockerContainerSummary(
            id: record.id.rawValue,
            names: ["/\(record.name.rawValue)"],
            image: record.image.rawValue,
            command: record.command.joined(separator: " "),
            created: Int64(record.createdAt.timeIntervalSince1970),
            state: record.state.rawValue,
            status: status(for: record)
        )
    }

    private func inspection(from record: ContainerRecord) -> DockerContainerInspection {
        DockerContainerInspection(
            id: record.id.rawValue,
            name: "/\(record.name.rawValue)",
            created: Self.format(record.createdAt),
            path: record.command[0],
            arguments: Array(record.command.dropFirst()),
            image: record.image.rawValue,
            state: DockerContainerState(
                status: record.state.rawValue,
                running: record.state == .running,
                paused: record.state == .paused,
                restarting: false,
                dead: record.state == .dead,
                exitCode: record.exitCode ?? 0,
                startedAt: record.startedAt.map(Self.format) ?? Self.zeroTimestamp,
                finishedAt: record.finishedAt.map(Self.format) ?? Self.zeroTimestamp
            ),
            config: DockerContainerConfig(
                image: record.image.rawValue,
                command: record.command,
                entrypoint: [],
                tty: false,
                openStdin: false
            )
        )
    }

    private func status(for record: ContainerRecord) -> String {
        switch record.state {
        case .created: "Created"
        case .running: "Up"
        case .paused: "Up (Paused)"
        case .exited: "Exited (\(record.exitCode ?? 0))"
        case .dead: "Dead"
        }
    }

    private static func apply(tag: String?, to reference: String) -> String {
        guard let tag, !tag.isEmpty, !reference.contains("@"), !reference.lastPathComponentContainsTag else {
            return reference
        }
        return "\(reference):\(tag)"
    }

    private static let zeroTimestamp = "0001-01-01T00:00:00Z"
    private static let attachUpgrade = "HTTP/1.1 101 UPGRADED\r\n" +
        "Content-Type: application/vnd.docker.multiplexed-stream\r\n" +
        "Connection: Upgrade\r\n" +
        "Upgrade: tcp\r\n\r\n"
    private static let waitResponseHeader = "HTTP/1.1 200 OK\r\n" +
        "Content-Type: application/json\r\n" +
        "Transfer-Encoding: chunked\r\n" +
        "Connection: close\r\n\r\n"

    private static func chunk(_ body: Data) -> Data {
        var result = Data(String(body.count, radix: 16).utf8)
        result.append(contentsOf: Data("\r\n".utf8))
        result.append(body)
        result.append(contentsOf: Data("\r\n".utf8))
        return result
    }

    private static func format(_ date: Date) -> String {
        date.ISO8601Format()
    }
}

public enum DockerEngineError: Error, Sendable {
    case imageNotFound(ImageReference)
    case commandRequired(ImageReference)
    case invalidRequest
}

public enum DockerEngineRoutes {
    public static func register(on router: Router, engine: DockerEngine) async {
        await router.register(method: .post, path: "/images/create") { request in
            do {
                guard let image = request.queryValue(named: "fromImage") else {
                    return .json(status: 400, value: DockerError("missing fromImage query parameter"))
                }
                let progress = try await engine.pull(image: image, tag: request.queryValue(named: "tag"))
                return .json(value: progress)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/containers/create") { request in
            do {
                let create = try JSONDecoder().decode(DockerContainerCreateRequest.self, from: request.body)
                let response = try await engine.create(create, requestedName: request.queryValue(named: "name"))
                return .json(status: 201, value: response)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .post, path: "/containers/{id}/start") { request in
            do {
                try await engine.start(request.pathParameters["id"]!)
                return HTTPResponse(statusCode: 204)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.registerStreaming(method: .post, path: "/containers/{id}/attach") { request, connection in
            await engine.attach(request.pathParameters["id"]!, connection: connection)
        }
        await router.register(method: .post, path: "/containers/{id}/stop") { request in
            do {
                try await engine.stop(request.pathParameters["id"]!)
                return HTTPResponse(statusCode: 204)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.registerStreaming(method: .post, path: "/containers/{id}/wait") { request, connection in
            await engine.streamWait(request.pathParameters["id"]!, connection: connection)
        }
        await router.register(method: .delete, path: "/containers/{id}") { request in
            do {
                try await engine.remove(request.pathParameters["id"]!, force: request.boolQueryValue(named: "force"))
                return HTTPResponse(statusCode: 204)
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .get, path: "/containers/{id}/json") { request in
            do {
                return .json(value: try await engine.inspect(request.pathParameters["id"]!))
            } catch {
                return dockerResponse(for: error)
            }
        }
        await router.register(method: .get, path: "/containers/json") { request in
            .json(value: await engine.list(includeStopped: request.boolQueryValue(named: "all")))
        }
    }
}

private extension HTTPRequest {
    func queryValue(named name: String) -> String? {
        queryItems.first(where: { $0.name == name })?.value
    }

    func boolQueryValue(named name: String) -> Bool {
        guard let value = queryValue(named: name) else { return false }
        return value == "1" || value.caseInsensitiveCompare("true") == .orderedSame
    }
}

private func dockerResponse(for error: Error) -> HTTPResponse {
    switch error {
    case DockerEngineError.imageNotFound(let image):
        .json(status: 404, value: DockerError("No such image: \(image.rawValue)"))
    case DockerEngineError.commandRequired(let image):
        .json(status: 400, value: DockerError("No command specified for image \(image.rawValue)"))
    case EngineContainerManagerError.notFound:
        .json(status: 404, value: DockerError("No such container"))
    case EngineContainerManagerError.runningContainerCannotBeRemoved:
        .json(status: 409, value: DockerError("cannot remove a running container"))
    case EngineContainerManagerError.notRunning:
        .json(status: 304, value: DockerError("container is not running"))
    default:
        .json(status: 500, value: DockerError("internal engine error"))
    }
}

private extension String {
    var lastPathComponentContainsTag: Bool {
        let lastComponent = split(separator: "/", omittingEmptySubsequences: false).last ?? ""
        return lastComponent.contains(":")
    }
}
