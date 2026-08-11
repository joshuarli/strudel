import Foundation
import EngineModel

/// Docker's `POST /containers/create` request. The host configuration is kept
/// typed at the API boundary so resource and isolation requests cannot vanish
/// while being translated to the native runtime.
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
    public let hostConfiguration: DockerHostConfiguration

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
        workingDirectory = try values.decodeIfPresent(String.self, forKey: .workingDirectory).flatMap { $0.isEmpty ? nil : $0 }
        // Compose serializes empty strings for image-default settings. Docker
        // defines an empty User/Hostname as "do not override the image", so
        // normalize those sentinels before runtime capability validation.
        user = try values.decodeIfPresent(String.self, forKey: .user).flatMap { $0.isEmpty ? nil : $0 }
        hostname = try values.decodeIfPresent(String.self, forKey: .hostname).flatMap { $0.isEmpty ? nil : $0 }
        networkingConfig = try values.decodeIfPresent(DockerNetworkingConfiguration.self, forKey: .networkingConfig)?.endpoints ?? [:]
        healthcheck = try values.decodeIfPresent(DockerHealthcheck.self, forKey: .healthcheck)
        tty = try values.decodeIfPresent(Bool.self, forKey: .tty) ?? false
        openStdin = try values.decodeIfPresent(Bool.self, forKey: .openStdin) ?? false
        let hostConfiguration = try values.decodeIfPresent(DockerHostConfiguration.self, forKey: .hostConfiguration)
        self.hostConfiguration = hostConfiguration ?? DockerHostConfiguration()
        publishedPorts = hostConfiguration?.publishedPorts ?? []
        networkMode = hostConfiguration?.networkMode
        binds = hostConfiguration?.binds ?? []
        mounts = hostConfiguration?.mounts ?? []
    }

    public func validateForCurrentRuntime() throws {
        try hostConfiguration.validateForCurrentRuntime()
    }
}

/// Docker wraps endpoint definitions inside `NetworkingConfig.EndpointsConfig`.
/// An explicit JSON `null` means no endpoint override, which Buildx uses for
/// its own bootstrap container.
public struct DockerNetworkingConfiguration: Decodable, Sendable {
    public let endpoints: [String: DockerNetworkEndpointConfiguration]

    enum CodingKeys: String, CodingKey {
        case endpoints = "EndpointsConfig"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        endpoints = try values.decodeIfPresent([String: DockerNetworkEndpointConfiguration].self, forKey: .endpoints) ?? [:]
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

public struct DockerRestartPolicy: Codable, Sendable, Equatable {
    public let name: String
    public let maximumRetryCount: Int

    public init(name: String = "no", maximumRetryCount: Int = 0) {
        self.name = name
        self.maximumRetryCount = maximumRetryCount
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? "no"
        maximumRetryCount = try values.decodeIfPresent(Int.self, forKey: .maximumRetryCount) ?? 0
    }

    public func configuration() throws -> ContainerRestartPolicy {
        guard maximumRetryCount >= 0 else {
            throw DockerContainerAPIError.invalidResource("RestartPolicy.MaximumRetryCount must not be negative")
        }
        let normalized = name.lowercased()
        guard let policyName = switch normalized {
        case "no", "": ContainerRestartPolicyName.no
        case "always": ContainerRestartPolicyName.always
        case "unless-stopped": ContainerRestartPolicyName.unlessStopped
        case "on-failure": ContainerRestartPolicyName.onFailure
        default: nil
        } else {
            throw DockerContainerAPIError.invalidResource("unsupported restart policy \(name)")
        }
        guard policyName == .onFailure || maximumRetryCount == 0 else {
            throw DockerContainerAPIError.invalidResource(
                "RestartPolicy.MaximumRetryCount is only valid with on-failure"
            )
        }
        return ContainerRestartPolicy(name: policyName, maximumRetryCount: maximumRetryCount)
    }

    private enum CodingKeys: String, CodingKey {
        case name = "Name"
        case maximumRetryCount = "MaximumRetryCount"
    }
}

public struct DockerLogConfiguration: Codable, Sendable, Equatable {
    public let type: String
    public let configuration: [String: String]

    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case configuration = "Config"
    }

    public init(type: String = "json-file", configuration: [String: String] = [:]) {
        self.type = type
        self.configuration = configuration
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decodeIfPresent(String.self, forKey: .type) ?? "json-file"
        configuration = try values.decodeIfPresent([String: String].self, forKey: .configuration) ?? [:]
    }

    public func driver() throws -> ContainerLogDriver {
        switch type.lowercased() {
        case "", "json-file": return .jsonFile
        case "none": return .none
        default:
            throw DockerContainerAPIError.unsupportedHostConfiguration("LogConfig.Type=\(type)")
        }
    }
}

public struct DockerContainerUpdateRequest: Decodable, Sendable, Equatable {
    public let restartPolicy: DockerRestartPolicy?
    public let memoryBytes: Int64?
    public let memorySwapBytes: Int64?
    public let memoryReservationBytes: Int64?
    public let nanoCPUs: Int64?
    public let cpuPeriod: Int64?
    public let cpuQuota: Int64?
    public let cpuShares: Int64?
    public let cpusetCPUs: String?
    public let pidsLimit: Int64?
    public let blkioWeight: Int64?

    enum CodingKeys: String, CodingKey {
        case restartPolicy = "RestartPolicy"
        case memoryBytes = "Memory"
        case memorySwapBytes = "MemorySwap"
        case memoryReservationBytes = "MemoryReservation"
        case nanoCPUs = "NanoCpus"
        case cpuPeriod = "CpuPeriod"
        case cpuQuota = "CpuQuota"
        case cpuShares = "CpuShares"
        case cpusetCPUs = "CpusetCpus"
        case pidsLimit = "PidsLimit"
        case blkioWeight = "BlkioWeight"
    }
}

public struct DockerContainerUpdateResponse: Encodable, Sendable, Equatable {
    public let warnings: [String]

    public init(warnings: [String] = []) {
        self.warnings = warnings
    }

    enum CodingKeys: String, CodingKey {
        case warnings = "Warnings"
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

/// The subset of Docker's host configuration that Strudel can either apply or
/// validate. Fields which the runtime cannot change are retained here so a
/// non-default request receives a Docker error instead of being ignored.
public struct DockerHostConfiguration: Decodable, Sendable {
    /// Docker clients, including Compose, often send the daemon's 64 MiB
    /// default explicitly. It is an observation of Docker's default, not a
    /// request to alter the guest's shared-memory mount. Keep raw
    /// `shmSizeBytes` for API fidelity and expose this separate boundary value
    /// for runtimes that only need to reject an actual customization.
    public static let defaultSharedMemorySizeBytes: Int64 = 64 * 1024 * 1024

    public let networkMode: String?
    public let publishedPorts: [PublishedPort]
    public let binds: [String]
    public let mounts: [DockerMount]
    public let memoryBytes: Int64?
    public let memorySwapBytes: Int64?
    public let memoryReservationBytes: Int64?
    public let nanoCPUs: Int64?
    public let cpuPeriod: Int64?
    public let cpuQuota: Int64?
    public let cpuShares: Int64?
    public let cpusetCPUs: String?
    public let pidsLimit: Int64?
    public let shmSizeBytes: Int64?
    public let readOnlyRootfs: Bool
    public let sysctls: [String: String]
    public let capAdd: [String]
    public let capDrop: [String]
    public let securityOptions: [String]
    public let initProcess: Bool
    public let dnsServers: [String]
    public let dnsSearchDomains: [String]
    public let dnsOptions: [String]
    public let tmpfs: [String: String]
    public let extraHosts: [String]
    public let logConfiguration: DockerLogConfiguration
    public let restartPolicy: DockerRestartPolicy

    /// A non-default shared-memory request. `nil` means the client omitted
    /// the option, requested zero, or repeated Docker's standard 64 MiB
    /// default.
    public var customSharedMemorySizeInBytes: UInt64? {
        guard
            let shmSizeBytes,
            shmSizeBytes > 0,
            shmSizeBytes != Self.defaultSharedMemorySizeBytes
        else {
            return nil
        }
        return UInt64(shmSizeBytes)
    }

    enum CodingKeys: String, CodingKey {
        case networkMode = "NetworkMode"
        case portBindings = "PortBindings"
        case binds = "Binds"
        case mounts = "Mounts"
        case memory = "Memory"
        case memorySwap = "MemorySwap"
        case memoryReservation = "MemoryReservation"
        case nanoCPUs = "NanoCpus"
        case cpuPeriod = "CpuPeriod"
        case cpuQuota = "CpuQuota"
        case cpuShares = "CpuShares"
        case cpusetCPUs = "CpusetCpus"
        case pidsLimit = "PidsLimit"
        case shmSize = "ShmSize"
        case readOnlyRootfs = "ReadonlyRootfs"
        case sysctls = "Sysctls"
        case capAdd = "CapAdd"
        case capDrop = "CapDrop"
        case securityOptions = "SecurityOpt"
        case initProcess = "Init"
        case dnsServers = "Dns"
        case dnsSearchDomains = "DnsSearch"
        case dnsOptions = "DnsOptions"
        case tmpfs = "Tmpfs"
        case extraHosts = "ExtraHosts"
        case logConfiguration = "LogConfig"
        case restartPolicy = "RestartPolicy"
    }

    public init() {
        networkMode = nil
        publishedPorts = []
        binds = []
        mounts = []
        memoryBytes = nil
        memorySwapBytes = nil
        memoryReservationBytes = nil
        nanoCPUs = nil
        cpuPeriod = nil
        cpuQuota = nil
        cpuShares = nil
        cpusetCPUs = nil
        pidsLimit = nil
        shmSizeBytes = nil
        readOnlyRootfs = false
        sysctls = [:]
        capAdd = []
        capDrop = []
        securityOptions = []
        initProcess = false
        dnsServers = []
        dnsSearchDomains = []
        dnsOptions = []
        tmpfs = [:]
        extraHosts = []
        logConfiguration = DockerLogConfiguration()
        restartPolicy = DockerRestartPolicy()
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        networkMode = try values.decodeIfPresent(String.self, forKey: .networkMode)
        binds = try values.decodeIfPresent([String].self, forKey: .binds) ?? []
        mounts = try values.decodeIfPresent([DockerMount].self, forKey: .mounts) ?? []
        memoryBytes = try values.decodeIfPresent(Int64.self, forKey: .memory)
        memorySwapBytes = try values.decodeIfPresent(Int64.self, forKey: .memorySwap)
        memoryReservationBytes = try values.decodeIfPresent(Int64.self, forKey: .memoryReservation)
        nanoCPUs = try values.decodeIfPresent(Int64.self, forKey: .nanoCPUs)
        cpuPeriod = try values.decodeIfPresent(Int64.self, forKey: .cpuPeriod)
        cpuQuota = try values.decodeIfPresent(Int64.self, forKey: .cpuQuota)
        cpuShares = try values.decodeIfPresent(Int64.self, forKey: .cpuShares)
        cpusetCPUs = try values.decodeIfPresent(String.self, forKey: .cpusetCPUs)
        pidsLimit = try values.decodeIfPresent(Int64.self, forKey: .pidsLimit)
        shmSizeBytes = try values.decodeIfPresent(Int64.self, forKey: .shmSize)
        readOnlyRootfs = try values.decodeIfPresent(Bool.self, forKey: .readOnlyRootfs) ?? false
        sysctls = try values.decodeIfPresent([String: String].self, forKey: .sysctls) ?? [:]
        capAdd = try values.decodeIfPresent([String].self, forKey: .capAdd) ?? []
        capDrop = try values.decodeIfPresent([String].self, forKey: .capDrop) ?? []
        securityOptions = try values.decodeIfPresent([String].self, forKey: .securityOptions) ?? []
        initProcess = try values.decodeIfPresent(Bool.self, forKey: .initProcess) ?? false
        dnsServers = try values.decodeIfPresent([String].self, forKey: .dnsServers) ?? []
        dnsSearchDomains = try values.decodeIfPresent([String].self, forKey: .dnsSearchDomains) ?? []
        dnsOptions = try values.decodeIfPresent([String].self, forKey: .dnsOptions) ?? []
        tmpfs = try values.decodeIfPresent([String: String].self, forKey: .tmpfs) ?? [:]
        extraHosts = try values.decodeIfPresent([String].self, forKey: .extraHosts) ?? []
        logConfiguration = try values.decodeIfPresent(DockerLogConfiguration.self, forKey: .logConfiguration) ?? DockerLogConfiguration()
        restartPolicy = try values.decodeIfPresent(DockerRestartPolicy.self, forKey: .restartPolicy) ?? DockerRestartPolicy()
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

    public func validateForCurrentRuntime() throws {
        if let nanoCPUs, nanoCPUs < 0 {
            throw DockerContainerAPIError.invalidResource("NanoCpus must not be negative")
        }
        if let nanoCPUs, nanoCPUs > 0 {
            let hostCores = Int64(ProcessInfo.processInfo.activeProcessorCount)
            guard nanoCPUs <= hostCores * 1_000_000_000 else {
                throw DockerContainerAPIError.invalidResource("NanoCpus exceeds the host CPU count")
            }
        }
        if let value = memorySwapBytes, value != 0 {
            throw DockerContainerAPIError.unsupportedHostConfiguration("MemorySwap")
        }
        if let value = memoryReservationBytes, value != 0 {
            throw DockerContainerAPIError.unsupportedHostConfiguration("MemoryReservation")
        }
        if let value = cpuPeriod, value != 0 {
            throw DockerContainerAPIError.unsupportedHostConfiguration("CpuPeriod")
        }
        if let value = cpuQuota, value != 0 {
            throw DockerContainerAPIError.unsupportedHostConfiguration("CpuQuota")
        }
        if let value = cpuShares, value != 0 {
            throw DockerContainerAPIError.unsupportedHostConfiguration("CpuShares")
        }
        if let value = cpusetCPUs, !value.isEmpty {
            throw DockerContainerAPIError.unsupportedHostConfiguration("CpusetCpus")
        }
        if let value = pidsLimit, value != 0 {
            throw DockerContainerAPIError.unsupportedHostConfiguration("PidsLimit")
        }
        if let value = shmSizeBytes, value < 0 {
            throw DockerContainerAPIError.invalidResource("ShmSize must not be negative")
        }
        for option in securityOptions {
            let normalized = option.lowercased().replacingOccurrences(of: "_", with: "-")
            guard normalized == "no-new-privileges" || normalized == "no-new-privileges=true" else {
                throw DockerContainerAPIError.unsupportedHostConfiguration("SecurityOpt=(option)")
            }
        }
        _ = try restartPolicy.configuration()
        _ = try logConfiguration.driver()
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
    public let tmpfsSizeBytes: Int64?
    public let tmpfsMode: UInt32?

    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case source = "Source"
        case target = "Target"
        case readOnly = "ReadOnly"
        case tmpfsOptions = "TmpfsOptions"
    }

    private struct DockerTmpfsOptions: Decodable, Sendable {
        let sizeBytes: Int64?
        let mode: UInt32?

        enum CodingKeys: String, CodingKey {
            case sizeBytes = "SizeBytes"
            case mode = "Mode"
        }
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decodeIfPresent(DockerMountType.self, forKey: .type) ?? .volume
        source = try values.decodeIfPresent(String.self, forKey: .source) ?? ""
        target = try values.decode(String.self, forKey: .target)
        readOnly = try values.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        let tmpfsOptions = try values.decodeIfPresent(DockerTmpfsOptions.self, forKey: .tmpfsOptions)
        tmpfsSizeBytes = tmpfsOptions?.sizeBytes
        tmpfsMode = tmpfsOptions?.mode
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
    case invalidResource(String)
    case unsupportedHostConfiguration(String)
    case invalidLogsParameter(String)

    public var message: String {
        switch self {
        case .invalidPortBinding: "invalid port binding"
        case .unsupportedPublishedHostAddress(let address): "published host address \(address) is not supported"
        case .invalidHealthcheck: "invalid healthcheck"
        case .invalidResource(let message): message
        case .unsupportedHostConfiguration(let field): "host configuration \(field) is not supported"
        case .invalidLogsParameter(let parameter): "invalid logs parameter: \(parameter)"
        }
    }
}

/// The query contract for `GET /containers/{id}/logs`. Docker's query boolean
/// parser treats any non-empty value other than a small false set as true; the
/// same rule is kept here so route handlers do not invent endpoint-specific
/// parsing.
public struct DockerLogsRequest: Sendable, Equatable {
    public let stdout: Bool
    public let stderr: Bool
    public let follow: Bool
    public let timestamps: Bool
    public let tail: Int?
    public let since: Date?
    public let until: Date?

    public init(
        stdout: Bool = true,
        stderr: Bool = true,
        follow: Bool = false,
        timestamps: Bool = false,
        tail: Int? = nil,
        since: Date? = nil,
        until: Date? = nil
    ) throws {
        guard stdout || stderr else {
            throw DockerContainerAPIError.invalidLogsParameter("stdout and stderr cannot both be false")
        }
        guard tail == nil || tail! >= 0 else {
            throw DockerContainerAPIError.invalidLogsParameter("tail")
        }
        guard since == nil || until == nil || since! <= until! else {
            throw DockerContainerAPIError.invalidLogsParameter("since must not be after until")
        }
        self.stdout = stdout
        self.stderr = stderr
        self.follow = follow
        self.timestamps = timestamps
        self.tail = tail
        self.since = since
        self.until = until
    }

    public init(queryItems: [HTTPQueryItem]) throws {
        func value(_ name: String) -> String? {
            queryItems.first(where: { $0.name == name })?.value
        }
        func bool(_ name: String, default defaultValue: Bool) -> Bool {
            guard let raw = value(name) else { return defaultValue }
            return !["", "0", "no", "false", "none"].contains(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        func date(_ name: String) throws -> Date? {
            guard let raw = value(name), !raw.isEmpty else { return nil }
            if let seconds = Double(raw) { return Date(timeIntervalSince1970: seconds) }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let parsed = formatter.date(from: raw) { return parsed }
            formatter.formatOptions = [.withInternetDateTime]
            guard let parsed = formatter.date(from: raw) else {
                throw DockerContainerAPIError.invalidLogsParameter(name)
            }
            return parsed
        }
        let rawTail = value("tail")
        let tail: Int? = if rawTail == nil || rawTail?.isEmpty == true || rawTail?.lowercased() == "all" {
            nil
        } else {
            Int(rawTail!).flatMap { $0 >= 0 ? $0 : nil }
        }
        try self.init(
            stdout: bool("stdout", default: true),
            stderr: bool("stderr", default: true),
            follow: bool("follow", default: false),
            timestamps: bool("timestamps", default: false),
            tail: tail,
            since: try date("since"),
            until: try date("until")
        )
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
    public let hostConfiguration: DockerContainerHostConfiguration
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
        hostConfiguration: DockerContainerHostConfiguration = DockerContainerHostConfiguration(),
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
        self.hostConfiguration = hostConfiguration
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
        case hostConfiguration = "HostConfig"
        case networkSettings = "NetworkSettings"
    }
}

public struct DockerContainerHostConfiguration: Encodable, Sendable, Equatable {
    public let memory: Int64
    public let memorySwap: Int64
    public let memoryReservation: Int64
    public let nanoCPUs: Int64
    public let shmSize: Int64
    public let readOnlyRootfs: Bool
    public let sysctls: [String: String]
    public let capAdd: [String]
    public let capDrop: [String]
    public let securityOptions: [String]
    public let initProcess: Bool
    public let tmpfs: [String: String]
    public let logConfiguration: DockerLogConfiguration
    public let restartPolicy: DockerRestartPolicy

    public init(
        memory: Int64 = 0,
        memorySwap: Int64 = 0,
        memoryReservation: Int64 = 0,
        nanoCPUs: Int64 = 0,
        shmSize: Int64 = 64 * 1024 * 1024,
        readOnlyRootfs: Bool = false,
        sysctls: [String: String] = [:],
        capAdd: [String] = [],
        capDrop: [String] = [],
        securityOptions: [String] = [],
        initProcess: Bool = false,
        tmpfs: [String: String] = [:],
        logConfiguration: DockerLogConfiguration = DockerLogConfiguration(),
        restartPolicy: DockerRestartPolicy = DockerRestartPolicy()
    ) {
        self.memory = memory
        self.memorySwap = memorySwap
        self.memoryReservation = memoryReservation
        self.nanoCPUs = nanoCPUs
        self.shmSize = shmSize
        self.readOnlyRootfs = readOnlyRootfs
        self.sysctls = sysctls
        self.capAdd = capAdd
        self.capDrop = capDrop
        self.securityOptions = securityOptions
        self.initProcess = initProcess
        self.tmpfs = tmpfs
        self.logConfiguration = logConfiguration
        self.restartPolicy = restartPolicy
    }

    enum CodingKeys: String, CodingKey {
        case memory = "Memory"
        case memorySwap = "MemorySwap"
        case memoryReservation = "MemoryReservation"
        case nanoCPUs = "NanoCpus"
        case shmSize = "ShmSize"
        case readOnlyRootfs = "ReadonlyRootfs"
        case sysctls = "Sysctls"
        case capAdd = "CapAdd"
        case capDrop = "CapDrop"
        case securityOptions = "SecurityOpt"
        case initProcess = "Init"
        case tmpfs = "Tmpfs"
        case logConfiguration = "LogConfig"
        case restartPolicy = "RestartPolicy"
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
/// smolvm counters. Zero-valued fields are intentional: Docker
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
