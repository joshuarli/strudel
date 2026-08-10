import Foundation
import EngineModel

/// Docker's `POST /containers/create` request. This deliberately decodes only
/// M2 fields; unsupported host configuration is rejected by the Engine layer
/// instead of being ignored.
public struct DockerContainerCreateRequest: Decodable, Sendable {
    public let image: String
    public let labels: [String: String]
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
        case labels = "Labels"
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
        labels = try values.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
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
    public let labels: [String: String]
    public let networkSettings: DockerContainerNetworkSettings

    public init(
        id: String,
        names: [String],
        image: String,
        command: String,
        created: Int64,
        state: String,
        status: String,
        labels: [String: String] = [:],
        networkSettings: DockerContainerNetworkSettings = DockerContainerNetworkSettings()
    ) {
        self.id = id
        self.names = names
        self.image = image
        self.command = command
        self.created = created
        self.state = state
        self.status = status
        self.labels = labels
        self.networkSettings = networkSettings
    }

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case names = "Names"
        case image = "Image"
        case command = "Command"
        case created = "Created"
        case state = "State"
        case status = "Status"
        case labels = "Labels"
        case networkSettings = "NetworkSettings"
    }
}

/// The subset of Docker's network attachment response needed by Compose and
/// Docker clients when reconciling an existing container.
public struct DockerContainerNetworkSettings: Encodable, Sendable {
    public let networks: [String: DockerContainerNetworkEndpoint]

    public init(networks: [String: DockerContainerNetworkEndpoint] = [:]) {
        self.networks = networks
    }

    enum CodingKeys: String, CodingKey {
        case networks = "Networks"
    }
}

public struct DockerContainerNetworkEndpoint: Encodable, Sendable {
    public let networkID: String
    public let endpointID: String
    public let gateway: String
    public let ipAddress: String
    public let ipPrefixLength: Int
    public let aliases: [String]

    public init(
        networkID: String,
        endpointID: String,
        gateway: String,
        ipAddress: String,
        ipPrefixLength: Int,
        aliases: [String] = []
    ) {
        self.networkID = networkID
        self.endpointID = endpointID
        self.gateway = gateway
        self.ipAddress = ipAddress
        self.ipPrefixLength = ipPrefixLength
        self.aliases = aliases
    }

    enum CodingKeys: String, CodingKey {
        case networkID = "NetworkID"
        case endpointID = "EndpointID"
        case gateway = "Gateway"
        case ipAddress = "IPAddress"
        case ipPrefixLength = "IPPrefixLen"
        case aliases = "Aliases"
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
    public let networkSettings: DockerContainerNetworkSettings

    public init(
        id: String,
        name: String,
        created: String,
        path: String,
        arguments: [String],
        image: String,
        state: DockerContainerState,
        config: DockerContainerConfig,
        networkSettings: DockerContainerNetworkSettings = DockerContainerNetworkSettings()
    ) {
        self.id = id
        self.name = name
        self.created = created
        self.path = path
        self.arguments = arguments
        self.image = image
        self.state = state
        self.config = config
        self.networkSettings = networkSettings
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
        case networkSettings = "NetworkSettings"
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
    public let labels: [String: String]
    public let command: [String]
    public let entrypoint: [String]
    public let tty: Bool
    public let openStdin: Bool

    public init(
        image: String,
        command: [String],
        entrypoint: [String],
        tty: Bool,
        openStdin: Bool,
        labels: [String: String] = [:]
    ) {
        self.image = image
        self.labels = labels
        self.command = command
        self.entrypoint = entrypoint
        self.tty = tty
        self.openStdin = openStdin
    }

    enum CodingKeys: String, CodingKey {
        case image = "Image"
        case labels = "Labels"
        case command = "Cmd"
        case entrypoint = "Entrypoint"
        case tty = "Tty"
        case openStdin = "OpenStdin"
    }
}

/// The stable subset of Docker's stats wire contract backed by native
/// Containerization counters. Zero-valued fields are intentional: Docker
/// clients expect the surrounding schema even when a guest omits a category.
public struct DockerContainerStats: Encodable, Sendable, Equatable {
    public let read: String
    public let preread: String
    public let pidsStats: DockerPidsStats
    public let blockIOStats: DockerBlockIOStats
    public let cpuStats: DockerCPUStats
    public let preCPUStats: DockerCPUStats
    public let memoryStats: DockerMemoryStats
    public let networks: [String: DockerNetworkStats]

    public init(
        read: String,
        preread: String,
        pidsStats: DockerPidsStats,
        blockIOStats: DockerBlockIOStats,
        cpuStats: DockerCPUStats,
        preCPUStats: DockerCPUStats,
        memoryStats: DockerMemoryStats,
        networks: [String: DockerNetworkStats]
    ) {
        self.read = read
        self.preread = preread
        self.pidsStats = pidsStats
        self.blockIOStats = blockIOStats
        self.cpuStats = cpuStats
        self.preCPUStats = preCPUStats
        self.memoryStats = memoryStats
        self.networks = networks
    }

    enum CodingKeys: String, CodingKey {
        case read = "read"
        case preread = "preread"
        case pidsStats = "pids_stats"
        case blockIOStats = "blkio_stats"
        case cpuStats = "cpu_stats"
        case preCPUStats = "precpu_stats"
        case memoryStats = "memory_stats"
        case networks = "networks"
    }
}

public struct DockerPidsStats: Encodable, Sendable, Equatable {
    public let current: UInt64
    public let limit: UInt64

    public init(current: UInt64, limit: UInt64) {
        self.current = current
        self.limit = limit
    }

    enum CodingKeys: String, CodingKey {
        case current = "current"
        case limit = "limit"
    }
}

public struct DockerBlockIOStats: Encodable, Sendable, Equatable {
    public let readBytes: UInt64
    public let writeBytes: UInt64
    public let readOperations: UInt64
    public let writeOperations: UInt64

    public init(readBytes: UInt64, writeBytes: UInt64, readOperations: UInt64, writeOperations: UInt64) {
        self.readBytes = readBytes
        self.writeBytes = writeBytes
        self.readOperations = readOperations
        self.writeOperations = writeOperations
    }

    enum CodingKeys: String, CodingKey {
        case ioServiceBytesRecursive = "io_service_bytes_recursive"
        case ioServicedRecursive = "io_serviced_recursive"
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(
            [
                DockerBlockIOOperation(operation: "Read", value: readBytes),
                DockerBlockIOOperation(operation: "Write", value: writeBytes),
            ],
            forKey: .ioServiceBytesRecursive
        )
        try values.encode(
            [
                DockerBlockIOOperation(operation: "Read", value: readOperations),
                DockerBlockIOOperation(operation: "Write", value: writeOperations),
            ],
            forKey: .ioServicedRecursive
        )
    }
}

private struct DockerBlockIOOperation: Encodable, Sendable {
    let operation: String
    let value: UInt64

    enum CodingKeys: String, CodingKey {
        case operation = "op"
        case value = "value"
    }
}

public struct DockerCPUStats: Encodable, Sendable, Equatable {
    public let usage: DockerCPUUsage
    public let systemCPUUsage: UInt64
    public let onlineCPUs: UInt32
    public let throttling: DockerCPUThrottling

    public init(
        usage: DockerCPUUsage,
        systemCPUUsage: UInt64,
        onlineCPUs: UInt32,
        throttling: DockerCPUThrottling
    ) {
        self.usage = usage
        self.systemCPUUsage = systemCPUUsage
        self.onlineCPUs = onlineCPUs
        self.throttling = throttling
    }

    enum CodingKeys: String, CodingKey {
        case usage = "cpu_usage"
        case systemCPUUsage = "system_cpu_usage"
        case onlineCPUs = "online_cpus"
        case throttling = "throttling_data"
    }
}

public struct DockerCPUUsage: Encodable, Sendable, Equatable {
    public let totalUsage: UInt64
    public let userUsage: UInt64
    public let systemUsage: UInt64

    public init(totalUsage: UInt64, userUsage: UInt64, systemUsage: UInt64) {
        self.totalUsage = totalUsage
        self.userUsage = userUsage
        self.systemUsage = systemUsage
    }

    enum CodingKeys: String, CodingKey {
        case totalUsage = "total_usage"
        case userUsage = "usage_in_usermode"
        case systemUsage = "usage_in_kernelmode"
    }
}

public struct DockerCPUThrottling: Encodable, Sendable, Equatable {
    public let periods: UInt64
    public let throttledPeriods: UInt64
    public let throttledTime: UInt64

    public init(periods: UInt64, throttledPeriods: UInt64, throttledTime: UInt64) {
        self.periods = periods
        self.throttledPeriods = throttledPeriods
        self.throttledTime = throttledTime
    }

    enum CodingKeys: String, CodingKey {
        case periods
        case throttledPeriods = "throttled_periods"
        case throttledTime = "throttled_time"
    }
}

public struct DockerMemoryStats: Encodable, Sendable, Equatable {
    public let usage: UInt64
    public let maxUsage: UInt64
    public let limit: UInt64
    public let stats: DockerMemoryCounters

    public init(usage: UInt64, maxUsage: UInt64, limit: UInt64, stats: DockerMemoryCounters) {
        self.usage = usage
        self.maxUsage = maxUsage
        self.limit = limit
        self.stats = stats
    }

    enum CodingKeys: String, CodingKey {
        case usage
        case maxUsage = "max_usage"
        case limit
        case stats
    }
}

public struct DockerMemoryCounters: Encodable, Sendable, Equatable {
    public let cache: UInt64

    public init(cache: UInt64) { self.cache = cache }

    enum CodingKeys: String, CodingKey { case cache }
}

public struct DockerNetworkStats: Encodable, Sendable, Equatable {
    public let receivedBytes: UInt64
    public let receivedPackets: UInt64
    public let receivedErrors: UInt64
    public let transmittedBytes: UInt64
    public let transmittedPackets: UInt64
    public let transmittedErrors: UInt64

    public init(
        receivedBytes: UInt64,
        receivedPackets: UInt64,
        receivedErrors: UInt64,
        transmittedBytes: UInt64,
        transmittedPackets: UInt64,
        transmittedErrors: UInt64
    ) {
        self.receivedBytes = receivedBytes
        self.receivedPackets = receivedPackets
        self.receivedErrors = receivedErrors
        self.transmittedBytes = transmittedBytes
        self.transmittedPackets = transmittedPackets
        self.transmittedErrors = transmittedErrors
    }

    enum CodingKeys: String, CodingKey {
        case receivedBytes = "rx_bytes"
        case receivedPackets = "rx_packets"
        case receivedErrors = "rx_errors"
        case transmittedBytes = "tx_bytes"
        case transmittedPackets = "tx_packets"
        case transmittedErrors = "tx_errors"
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
