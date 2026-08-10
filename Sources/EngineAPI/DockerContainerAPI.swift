import Foundation

/// Docker's `POST /containers/create` request. This deliberately decodes only
/// M2 fields; unsupported host configuration is rejected by the Engine layer
/// instead of being ignored.
public struct DockerContainerCreateRequest: Decodable, Sendable {
    public let image: String
    public let command: [String]?
    public let entrypoint: [String]?

    enum CodingKeys: String, CodingKey {
        case image = "Image"
        case command = "Cmd"
        case entrypoint = "Entrypoint"
    }
}

public struct DockerContainerCreateResponse: Encodable, Sendable {
    public let id: String
    public let warnings: [String]

    public init(id: String, warnings: [String] = []) {
        self.id = id
        self.warnings = warnings
    }

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case warnings = "Warnings"
    }
}

public struct DockerContainerSummary: Encodable, Sendable {
    public let id: String
    public let names: [String]
    public let image: String
    public let command: String
    public let created: Int64
    public let state: String
    public let status: String

    public init(id: String, names: [String], image: String, command: String, created: Int64, state: String, status: String) {
        self.id = id
        self.names = names
        self.image = image
        self.command = command
        self.created = created
        self.state = state
        self.status = status
    }

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case names = "Names"
        case image = "Image"
        case command = "Command"
        case created = "Created"
        case state = "State"
        case status = "Status"
    }
}

public struct DockerContainerInspection: Encodable, Sendable {
    public let id: String
    public let name: String
    public let created: String
    public let path: String
    public let arguments: [String]
    public let image: String
    public let state: DockerContainerState
    public let config: DockerContainerConfig

    public init(id: String, name: String, created: String, path: String, arguments: [String], image: String, state: DockerContainerState, config: DockerContainerConfig) {
        self.id = id
        self.name = name
        self.created = created
        self.path = path
        self.arguments = arguments
        self.image = image
        self.state = state
        self.config = config
    }

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case created = "Created"
        case path = "Path"
        case arguments = "Args"
        case image = "Image"
        case state = "State"
        case config = "Config"
    }
}

public struct DockerContainerState: Encodable, Sendable {
    public let status: String
    public let running: Bool
    public let paused: Bool
    public let restarting: Bool
    public let dead: Bool
    public let exitCode: Int32
    public let startedAt: String
    public let finishedAt: String

    public init(status: String, running: Bool, paused: Bool, restarting: Bool, dead: Bool, exitCode: Int32, startedAt: String, finishedAt: String) {
        self.status = status
        self.running = running
        self.paused = paused
        self.restarting = restarting
        self.dead = dead
        self.exitCode = exitCode
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    enum CodingKeys: String, CodingKey {
        case status = "Status"
        case running = "Running"
        case paused = "Paused"
        case restarting = "Restarting"
        case dead = "Dead"
        case exitCode = "ExitCode"
        case startedAt = "StartedAt"
        case finishedAt = "FinishedAt"
    }
}

public struct DockerContainerConfig: Encodable, Sendable {
    public let image: String
    public let command: [String]
    public let entrypoint: [String]
    public let tty: Bool
    public let openStdin: Bool

    public init(image: String, command: [String], entrypoint: [String], tty: Bool, openStdin: Bool) {
        self.image = image
        self.command = command
        self.entrypoint = entrypoint
        self.tty = tty
        self.openStdin = openStdin
    }

    enum CodingKeys: String, CodingKey {
        case image = "Image"
        case command = "Cmd"
        case entrypoint = "Entrypoint"
        case tty = "Tty"
        case openStdin = "OpenStdin"
    }
}

public struct DockerImagePullProgress: Encodable, Sendable {
    public let status: String
    public let id: String

    public init(status: String, id: String) {
        self.status = status
        self.id = id
    }
}

public struct DockerContainerWaitResponse: Encodable, Sendable {
    public let statusCode: Int32

    public init(statusCode: Int32) {
        self.statusCode = statusCode
    }

    enum CodingKeys: String, CodingKey {
        case statusCode = "StatusCode"
    }
}
