import Foundation
import EngineModel

/// Docker's `POST /containers/create` request. This deliberately decodes only
/// M2 fields; unsupported host configuration is rejected by the Engine layer
/// instead of being ignored.
public struct DockerContainerCreateRequest: Decodable, Sendable {
    public let image: String
    public let command: [String]?
    public let entrypoint: [String]?
    public let environment: [String]?
    public let workingDirectory: String?
    public let user: String?
    public let hostname: String?
    public let networkingConfig: [String: DockerNetworkEndpointConfiguration]
    public let healthcheck: DockerHealthcheck?
    public let tty: Bool
    public let openStdin: Bool
    public let publishedPorts: [PublishedPort]
    public let networkMode: String?
    public let binds: [String]
    public let mounts: [DockerMount]

    enum CodingKeys: String, CodingKey {
        case image = "Image"
        case command = "Cmd"
        case entrypoint = "Entrypoint"
        case environment = "Env"
        case workingDirectory = "WorkingDir"
        case user = "User"
        case hostname = "Hostname"
        case networkingConfig = "NetworkingConfig"
        case healthcheck = "Healthcheck"
        case tty = "Tty"
        case openStdin = "OpenStdin"
        case hostConfiguration = "HostConfig"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        image = try values.decode(String.self, forKey: .image)
        command = try values.decodeIfPresent([String].self, forKey: .command)
        entrypoint = try values.decodeIfPresent([String].self, forKey: .entrypoint)
        environment = try values.decodeIfPresent([String].self, forKey: .environment)
        workingDirectory = try values.decodeIfPresent(String.self, forKey: .workingDirectory)
        user = try values.decodeIfPresent(String.self, forKey: .user)
        hostname = try values.decodeIfPresent(String.self, forKey: .hostname)
        networkingConfig = try values.decodeIfPresent([String: DockerNetworkEndpointConfiguration].self, forKey: .networkingConfig) ?? [:]
        healthcheck = try values.decodeIfPresent(DockerHealthcheck.self, forKey: .healthcheck)
        tty = try values.decodeIfPresent(Bool.self, forKey: .tty) ?? false
        openStdin = try values.decodeIfPresent(Bool.self, forKey: .openStdin) ?? false
        let hostConfiguration = try values.decodeIfPresent(DockerHostConfiguration.self, forKey: .hostConfiguration)
        publishedPorts = hostConfiguration?.publishedPorts ?? []
        networkMode = hostConfiguration?.networkMode
        binds = hostConfiguration?.binds ?? []
        mounts = hostConfiguration?.mounts ?? []
    }
}

public struct DockerHealthcheck: Decodable, Sendable, Equatable {
    public let test: [String]
    public let intervalNanoseconds: UInt64
    public let timeoutNanoseconds: UInt64
    public let startPeriodNanoseconds: UInt64
    public let retries: Int

    enum CodingKeys: String, CodingKey {
        case test = "Test"
        case interval = "Interval"
        case timeout = "Timeout"
        case startPeriod = "StartPeriod"
        case retries = "Retries"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        test = try values.decodeIfPresent([String].self, forKey: .test) ?? []
        intervalNanoseconds = try values.decodeIfPresent(UInt64.self, forKey: .interval) ?? 30_000_000_000
        timeoutNanoseconds = try values.decodeIfPresent(UInt64.self, forKey: .timeout) ?? 30_000_000_000
        startPeriodNanoseconds = try values.decodeIfPresent(UInt64.self, forKey: .startPeriod) ?? 0
        retries = try values.decodeIfPresent(Int.self, forKey: .retries) ?? 3
        guard intervalNanoseconds > 0, timeoutNanoseconds > 0, retries >= 0 else {
            throw DockerContainerAPIError.invalidHealthcheck
        }
    }

    public var isDisabled: Bool { test.first == "NONE" }

    public var command: [String] {
        guard !isDisabled else { return [] }
        guard test.first == "CMD-SHELL" else { return Array(test.dropFirst()) }
        return ["/bin/sh", "-c", test.dropFirst().joined(separator: " ")]
    }
}

public struct DockerNetworkEndpointConfiguration: Decodable, Sendable {
    public let aliases: [String]
    public let ipv4Address: String?

    enum CodingKeys: String, CodingKey {
        case aliases = "Aliases"
        case ipv4Address = "IPAMConfig"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        aliases = try values.decodeIfPresent([String].self, forKey: .aliases) ?? []
        if values.contains(.ipv4Address), try !values.decodeNil(forKey: .ipv4Address) {
            let ipam = try values.decode(DockerEndpointIPAMConfiguration.self, forKey: .ipv4Address)
            ipv4Address = ipam.ipv4Address
        } else {
            ipv4Address = nil
        }
    }
}

private struct DockerEndpointIPAMConfiguration: Decodable, Sendable {
    let ipv4Address: String?

    enum CodingKeys: String, CodingKey {
        case ipv4Address = "IPv4Address"
    }
}

/// The subset of Docker's host configuration that affects the network
/// contract. Parsing the dynamic wire map here prevents `PortBindings` from
/// becoming an unvalidated string dictionary in Engine code.
public struct DockerHostConfiguration: Decodable, Sendable {
    public let networkMode: String?
    public let publishedPorts: [PublishedPort]
    public let binds: [String]
    public let mounts: [DockerMount]

    enum CodingKeys: String, CodingKey {
        case networkMode = "NetworkMode"
        case portBindings = "PortBindings"
        case binds = "Binds"
        case mounts = "Mounts"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        networkMode = try values.decodeIfPresent(String.self, forKey: .networkMode)
        binds = try values.decodeIfPresent([String].self, forKey: .binds) ?? []
        mounts = try values.decodeIfPresent([DockerMount].self, forKey: .mounts) ?? []
        let hasPortBindings: Bool
        if values.contains(.portBindings) {
            hasPortBindings = try !values.decodeNil(forKey: .portBindings)
        } else {
            hasPortBindings = false
        }
        guard hasPortBindings else {
            publishedPorts = []
            return
        }

        let bindings = try values.nestedContainer(keyedBy: DynamicKey.self, forKey: .portBindings)
        var parsed: [PublishedPort] = []
        for key in bindings.allKeys {
            guard try !bindings.decodeNil(forKey: key) else { continue }
            let specification = try DockerPortSpecification(key.stringValue)
            let hostBindings = try bindings.decode([DockerHostPortBinding].self, forKey: key)
            for hostBinding in hostBindings {
                guard hostBinding.hostIP.isEmpty || hostBinding.hostIP == "127.0.0.1" else {
                    throw DockerContainerAPIError.unsupportedPublishedHostAddress(hostBinding.hostIP)
                }
                parsed.append(
                    PublishedPort(
                        hostPort: hostBinding.hostPort,
                        containerPort: specification.containerPort,
                        transport: specification.transport
                    )
                )
            }
        }
        publishedPorts = parsed.sorted {
            ($0.transport.rawValue, $0.containerPort, $0.hostPort) < ($1.transport.rawValue, $1.containerPort, $1.hostPort)
        }
    }
}

public enum DockerMountType: String, Decodable, Sendable {
    case bind
    case volume
    case tmpfs
}

public struct DockerMount: Decodable, Sendable {
    public let type: DockerMountType
    public let source: String
    public let target: String
    public let readOnly: Bool

    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case source = "Source"
        case target = "Target"
        case readOnly = "ReadOnly"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decodeIfPresent(DockerMountType.self, forKey: .type) ?? .volume
        source = try values.decodeIfPresent(String.self, forKey: .source) ?? ""
        target = try values.decode(String.self, forKey: .target)
        readOnly = try values.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
    }
}

private struct DockerHostPortBinding: Decodable, Sendable {
    let hostIP: String
    let hostPort: UInt16

    enum CodingKeys: String, CodingKey {
        case hostIP = "HostIp"
        case hostPort = "HostPort"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        hostIP = try values.decodeIfPresent(String.self, forKey: .hostIP) ?? ""
        let rawPort = try values.decodeIfPresent(String.self, forKey: .hostPort) ?? "0"
        guard let port = UInt16(rawPort) else { throw DockerContainerAPIError.invalidPortBinding }
        hostPort = port
    }
}

private struct DockerPortSpecification: Sendable {
    let containerPort: UInt16
    let transport: TransportProtocol

    init(_ rawValue: String) throws {
        let components = rawValue.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2,
              let port = UInt16(components[0]),
              let transport = TransportProtocol(rawValue: String(components[1])) else {
            throw DockerContainerAPIError.invalidPortBinding
        }
        containerPort = port
        self.transport = transport
    }
}

private struct DynamicKey: CodingKey {
    let stringValue: String
    init?(stringValue: String) { self.stringValue = stringValue }
    let intValue: Int? = nil
    init?(intValue: Int) { return nil }
}

public enum DockerContainerAPIError: Error, Equatable, Sendable {
    case invalidPortBinding
    case unsupportedPublishedHostAddress(String)
    case invalidHealthcheck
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
    public let health: DockerContainerHealth?

    public init(status: String, running: Bool, paused: Bool, restarting: Bool, dead: Bool, exitCode: Int32, startedAt: String, finishedAt: String, health: DockerContainerHealth? = nil) {
        self.status = status
        self.running = running
        self.paused = paused
        self.restarting = restarting
        self.dead = dead
        self.exitCode = exitCode
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.health = health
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
        case health = "Health"
    }
}

public struct DockerContainerHealth: Encodable, Sendable, Equatable {
    public let status: String
    public let failingStreak: Int

    public init(status: String, failingStreak: Int = 0) {
        self.status = status
        self.failingStreak = failingStreak
    }

    enum CodingKeys: String, CodingKey {
        case status = "Status"
        case failingStreak = "FailingStreak"
        case log = "Log"
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(status, forKey: .status)
        try values.encode(failingStreak, forKey: .failingStreak)
        try values.encode([String](), forKey: .log)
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

public struct DockerExecCreateRequest: Decodable, Sendable {
    public let command: [String]
    public let attachStdin: Bool
    public let tty: Bool

    enum CodingKeys: String, CodingKey {
        case command = "Cmd"
        case attachStdin = "AttachStdin"
        case tty = "Tty"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        command = try values.decode([String].self, forKey: .command)
        attachStdin = try values.decodeIfPresent(Bool.self, forKey: .attachStdin) ?? false
        tty = try values.decodeIfPresent(Bool.self, forKey: .tty) ?? false
    }
}

public struct DockerExecCreateResponse: Encodable, Sendable {
    public let id: String
    public init(id: String) { self.id = id }
    enum CodingKeys: String, CodingKey { case id = "Id" }
}

public struct DockerExecInspection: Encodable, Sendable {
    public let id: String
    public let running: Bool
    public let exitCode: Int32
    public let processConfig: DockerExecProcessConfig

    public init(id: String, running: Bool, exitCode: Int32, processConfig: DockerExecProcessConfig) {
        self.id = id
        self.running = running
        self.exitCode = exitCode
        self.processConfig = processConfig
    }

    enum CodingKeys: String, CodingKey {
        case id = "ID"
        case running = "Running"
        case exitCode = "ExitCode"
        case processConfig = "ProcessConfig"
    }
}

public struct DockerExecProcessConfig: Encodable, Sendable {
    public let entrypoint: String
    public let arguments: [String]
    public let tty: Bool

    public init(entrypoint: String, arguments: [String], tty: Bool) {
        self.entrypoint = entrypoint
        self.arguments = arguments
        self.tty = tty
    }

    enum CodingKeys: String, CodingKey {
        case entrypoint = "entrypoint"
        case arguments = "arguments"
        case tty = "tty"
    }
}
