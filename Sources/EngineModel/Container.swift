import Foundation

public struct ContainerID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// A Docker container name without Docker's presentation-only leading slash.
///
/// Engine state stores the canonical form (`web`); API serializers add `/` only
/// where Docker's wire contract requires it. This prevents equivalent names
/// from being persisted under two keys.
public struct ContainerName: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw ContainerNameError.empty
        }
        guard !rawValue.contains("/"),
              let first = rawValue.unicodeScalars.first,
              Self.isAlphaNumeric(first),
              rawValue.unicodeScalars.allSatisfy(Self.isNameCharacter) else {
            throw ContainerNameError.invalid
        }
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    private static func isAlphaNumeric(_ scalar: Unicode.Scalar) -> Bool {
        ("A"..."Z").contains(Character(scalar)) ||
            ("a"..."z").contains(Character(scalar)) ||
            ("0"..."9").contains(Character(scalar))
    }

    private static func isNameCharacter(_ scalar: Unicode.Scalar) -> Bool {
        isAlphaNumeric(scalar) || scalar == "_" || scalar == "." || scalar == "-"
    }
}

public enum ContainerNameError: Error, Equatable, Sendable {
    case empty
    case invalid
}

public enum ContainerSelector: Hashable, Sendable, Equatable {
    case id(ContainerID)
    case name(ContainerName)
}

public enum ContainerLifecycleState: String, Codable, Sendable {
    case created
    case running
    case paused
    case exited
    case dead
    case restarting
}

/// The process I/O contract requested at container creation. Keeping it in the
/// record prevents attach, inspect, and the native runtime from independently
/// inferring terminal behavior from unrelated request flags.
public struct ContainerIOConfiguration: Codable, Equatable, Sendable {
    public let terminal: Bool
    public let openStdin: Bool

    public init(terminal: Bool = false, openStdin: Bool = false) {
        self.terminal = terminal
        self.openStdin = openStdin
    }
}

public enum ContainerMountKind: String, Codable, Equatable, Sendable {
    case host
    case tmpfs
}

/// The user-visible portion of a container's native runtime specification.
/// It is persisted with the Engine record so a daemon restart can prepare the
/// same guest again instead of retaining an identity that cannot be started.
public struct ContainerMount: Codable, Equatable, Sendable {
    public let kind: ContainerMountKind
    public let sourcePath: String
    public let destinationPath: String
    public let readOnly: Bool
    public let options: [String]

    public init(
        sourcePath: String,
        destinationPath: String,
        readOnly: Bool = false,
        kind: ContainerMountKind = .host,
        options: [String] = []
    ) throws {
        guard kind == .tmpfs || (sourcePath.hasPrefix("/") && !sourcePath.contains("\0")) else {
            throw ContainerMountError.invalidSource
        }
        guard destinationPath.hasPrefix("/"), !destinationPath.contains("\0"),
              !destinationPath.split(separator: "/").contains("..") else {
            throw ContainerMountError.invalidDestination
        }
        self.kind = kind
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.readOnly = readOnly
        self.options = options
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            sourcePath: values.decode(String.self, forKey: .sourcePath),
            destinationPath: values.decode(String.self, forKey: .destinationPath),
            readOnly: values.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false,
            kind: values.decodeIfPresent(ContainerMountKind.self, forKey: .kind) ?? .host,
            options: values.decodeIfPresent([String].self, forKey: .options) ?? []
        )
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case sourcePath
        case destinationPath
        case readOnly
        case options
    }
}

public enum ContainerMountError: Error, Equatable, Sendable {
    case invalidSource
    case invalidDestination
}

/// Configuration required to reconstruct a container's native process after
/// the daemon has been restarted. Network membership remains owned by the
/// Engine's persisted NetworkRecord; this value only describes the guest.
public struct ContainerRuntimeConfiguration: Codable, Equatable, Sendable {
    public let networking: Bool
    /// Host-to-guest TCP mappings installed by a native runtime at VM creation.
    /// They are persisted so a daemon restart reconstructs the same Compose
    /// service publication instead of falling back to an in-process relay.
    public let publishedPorts: [PublishedPort]
    /// The image source consumed by the native runtime. It differs from the
    /// Docker-facing image name only for loaded or locally built archives,
    /// where smolvm must receive a durable local archive path instead of a tag
    /// that does not exist in any registry.
    public let nativeImage: ImageReference?
    public let environment: [String]?
    public let workingDirectory: String?
    public let user: String?
    public let hostname: String?
    public let mounts: [ContainerMount]
    public let resources: ContainerResourceConfiguration
    public let rootfsReadOnly: Bool
    public let shmSizeInBytes: UInt64?
    public let sysctls: [String: String]
    public let capAdd: [String]
    public let capDrop: [String]
    public let noNewPrivileges: Bool
    public let initProcess: Bool
    public let dnsServers: [String]
    public let dnsSearchDomains: [String]
    public let dnsOptions: [String]
    public let logDriver: ContainerLogDriver
    public let restartPolicy: ContainerRestartPolicy

    public init(
        networking: Bool = true,
        publishedPorts: [PublishedPort] = [],
        nativeImage: ImageReference? = nil,
        environment: [String]? = nil,
        workingDirectory: String? = nil,
        user: String? = nil,
        hostname: String? = nil,
        mounts: [ContainerMount] = [],
        resources: ContainerResourceConfiguration = ContainerResourceConfiguration(),
        rootfsReadOnly: Bool = false,
        shmSizeInBytes: UInt64? = nil,
        sysctls: [String: String] = [:],
        capAdd: [String] = [],
        capDrop: [String] = [],
        noNewPrivileges: Bool = false,
        initProcess: Bool = false,
        dnsServers: [String] = [],
        dnsSearchDomains: [String] = [],
        dnsOptions: [String] = [],
        logDriver: ContainerLogDriver = .jsonFile,
        restartPolicy: ContainerRestartPolicy = ContainerRestartPolicy()
    ) {
        self.networking = networking
        self.publishedPorts = publishedPorts
        self.nativeImage = nativeImage
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.user = user
        self.hostname = hostname
        self.mounts = mounts
        self.resources = resources
        self.rootfsReadOnly = rootfsReadOnly
        self.shmSizeInBytes = shmSizeInBytes
        self.sysctls = sysctls
        self.capAdd = capAdd
        self.capDrop = capDrop
        self.noNewPrivileges = noNewPrivileges
        self.initProcess = initProcess
        self.dnsServers = dnsServers
        self.dnsSearchDomains = dnsSearchDomains
        self.dnsOptions = dnsOptions
        self.logDriver = logDriver
        self.restartPolicy = restartPolicy
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            networking: try values.decodeIfPresent(Bool.self, forKey: .networking) ?? true,
            publishedPorts: try values.decodeIfPresent([PublishedPort].self, forKey: .publishedPorts) ?? [],
            nativeImage: try values.decodeIfPresent(ImageReference.self, forKey: .nativeImage),
            environment: try values.decodeIfPresent([String].self, forKey: .environment),
            workingDirectory: try values.decodeIfPresent(String.self, forKey: .workingDirectory),
            user: try values.decodeIfPresent(String.self, forKey: .user),
            hostname: try values.decodeIfPresent(String.self, forKey: .hostname),
            mounts: try values.decodeIfPresent([ContainerMount].self, forKey: .mounts) ?? [],
            resources: try values.decodeIfPresent(ContainerResourceConfiguration.self, forKey: .resources) ?? ContainerResourceConfiguration(),
            rootfsReadOnly: try values.decodeIfPresent(Bool.self, forKey: .rootfsReadOnly) ?? false,
            shmSizeInBytes: try values.decodeIfPresent(UInt64.self, forKey: .shmSizeInBytes),
            sysctls: try values.decodeIfPresent([String: String].self, forKey: .sysctls) ?? [:],
            capAdd: try values.decodeIfPresent([String].self, forKey: .capAdd) ?? [],
            capDrop: try values.decodeIfPresent([String].self, forKey: .capDrop) ?? [],
            noNewPrivileges: try values.decodeIfPresent(Bool.self, forKey: .noNewPrivileges) ?? false,
            initProcess: try values.decodeIfPresent(Bool.self, forKey: .initProcess) ?? false,
            dnsServers: try values.decodeIfPresent([String].self, forKey: .dnsServers) ?? [],
            dnsSearchDomains: try values.decodeIfPresent([String].self, forKey: .dnsSearchDomains) ?? [],
            dnsOptions: try values.decodeIfPresent([String].self, forKey: .dnsOptions) ?? [],
            logDriver: try values.decodeIfPresent(ContainerLogDriver.self, forKey: .logDriver) ?? .jsonFile,
            restartPolicy: try values.decodeIfPresent(ContainerRestartPolicy.self, forKey: .restartPolicy) ?? ContainerRestartPolicy()
        )
    }

    private enum CodingKeys: String, CodingKey {
        case networking
        case publishedPorts
        case nativeImage
        case environment
        case workingDirectory
        case user
        case hostname
        case mounts
        case resources
        case rootfsReadOnly
        case shmSizeInBytes
        case sysctls
        case capAdd
        case capDrop
        case noNewPrivileges
        case initProcess
        case dnsServers
        case dnsSearchDomains
        case dnsOptions
        case logDriver
        case restartPolicy
    }
}

public enum ContainerStateTransitionError: Error, Equatable, Sendable {
    case cannotStart(ContainerLifecycleState)
    case cannotExit(ContainerLifecycleState)
    case cannotRemove(ContainerLifecycleState)
}

/// Persistent Engine-facing state. This is deliberately independent from the
/// native VM object: a Docker container keeps its identity and inspectable
/// history even when the runtime has already been stopped or removed.
public struct ContainerRecord: Codable, Equatable, Sendable {
    public let id: ContainerID
    public let name: ContainerName
    public let image: ImageReference
    public let labels: [String: String]
    public let command: [String]
    public let io: ContainerIOConfiguration
    public private(set) var runtimeConfiguration: ContainerRuntimeConfiguration
    public var state: ContainerLifecycleState
    public let createdAt: Date
    public private(set) var startedAt: Date?
    public private(set) var finishedAt: Date?
    public private(set) var exitCode: Int32?

    public init(
        id: ContainerID,
        name: ContainerName,
        image: ImageReference,
        labels: [String: String] = [:],
        command: [String],
        io: ContainerIOConfiguration = ContainerIOConfiguration(),
        runtimeConfiguration: ContainerRuntimeConfiguration = ContainerRuntimeConfiguration(),
        state: ContainerLifecycleState = .created,
        createdAt: Date = Date(),
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        exitCode: Int32? = nil
    ) throws {
        guard !command.isEmpty else {
            throw ContainerRecordError.emptyCommand
        }
        self.id = id
        self.name = name
        self.image = image
        self.labels = labels
        self.command = command
        self.io = io
        self.runtimeConfiguration = runtimeConfiguration
        self.state = state
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.exitCode = exitCode
        try validateLifecycleMetadata()
    }

    public mutating func markRunning(at date: Date = Date()) throws {
        guard state == .created || state == .exited || state == .restarting else {
            throw ContainerStateTransitionError.cannotStart(state)
        }
        state = .running
        startedAt = date
        finishedAt = nil
        exitCode = nil
    }

    public mutating func setRestartPolicy(_ policy: ContainerRestartPolicy) {
        let configuration = runtimeConfiguration
        runtimeConfiguration = ContainerRuntimeConfiguration(
            networking: configuration.networking,
            environment: configuration.environment,
            workingDirectory: configuration.workingDirectory,
            user: configuration.user,
            hostname: configuration.hostname,
            mounts: configuration.mounts,
            resources: configuration.resources,
            rootfsReadOnly: configuration.rootfsReadOnly,
            shmSizeInBytes: configuration.shmSizeInBytes,
            sysctls: configuration.sysctls,
            capAdd: configuration.capAdd,
            capDrop: configuration.capDrop,
            noNewPrivileges: configuration.noNewPrivileges,
            initProcess: configuration.initProcess,
            dnsServers: configuration.dnsServers,
            dnsSearchDomains: configuration.dnsSearchDomains,
            dnsOptions: configuration.dnsOptions,
            logDriver: configuration.logDriver,
            restartPolicy: policy
        )
    }

    public mutating func markRestarting() throws {
        guard state == .running || state == .exited else {
            throw ContainerStateTransitionError.cannotStart(state)
        }
        state = .restarting
    }

    public mutating func markExited(code: Int32, at date: Date = Date()) throws {
        guard state == .running || state == .restarting else {
            throw ContainerStateTransitionError.cannotExit(state)
        }
        state = .exited
        finishedAt = date
        exitCode = code
    }

    public mutating func markDead(at date: Date = Date()) throws {
        guard state == .running || state == .restarting else {
            throw ContainerStateTransitionError.cannotExit(state)
        }
        state = .dead
        finishedAt = date
        exitCode = nil
    }

    public func validateRemoval() throws {
        guard state == .created || state == .exited || state == .dead else {
            throw ContainerStateTransitionError.cannotRemove(state)
        }
    }

    private func validateLifecycleMetadata() throws {
        switch state {
        case .created:
            guard startedAt == nil, finishedAt == nil, exitCode == nil else {
                throw ContainerRecordError.invalidLifecycleMetadata(state)
            }
        case .running, .paused:
            guard startedAt != nil, finishedAt == nil, exitCode == nil else {
                throw ContainerRecordError.invalidLifecycleMetadata(state)
            }
        case .restarting:
            guard startedAt != nil else {
                throw ContainerRecordError.invalidLifecycleMetadata(state)
            }
        case .exited:
            guard startedAt != nil, finishedAt != nil, exitCode != nil else {
                throw ContainerRecordError.invalidLifecycleMetadata(state)
            }
        case .dead:
            guard startedAt != nil, finishedAt != nil else {
                throw ContainerRecordError.invalidLifecycleMetadata(state)
            }
        }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case image
        case labels
        case command
        case io
        case runtimeConfiguration
        case state
        case createdAt
        case startedAt
        case finishedAt
        case exitCode
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: values.decode(ContainerID.self, forKey: .id),
            name: values.decode(ContainerName.self, forKey: .name),
            image: values.decode(ImageReference.self, forKey: .image),
            labels: try values.decodeIfPresent([String: String].self, forKey: .labels) ?? [:],
            command: values.decode([String].self, forKey: .command),
            io: try values.decodeIfPresent(ContainerIOConfiguration.self, forKey: .io) ?? ContainerIOConfiguration(),
            runtimeConfiguration: try values.decodeIfPresent(ContainerRuntimeConfiguration.self, forKey: .runtimeConfiguration) ?? ContainerRuntimeConfiguration(),
            state: values.decode(ContainerLifecycleState.self, forKey: .state),
            createdAt: values.decode(Date.self, forKey: .createdAt),
            startedAt: values.decodeIfPresent(Date.self, forKey: .startedAt),
            finishedAt: values.decodeIfPresent(Date.self, forKey: .finishedAt),
            exitCode: values.decodeIfPresent(Int32.self, forKey: .exitCode)
        )
    }
}

public enum ContainerRecordError: Error, Equatable, Sendable {
    case emptyCommand
    case invalidLifecycleMetadata(ContainerLifecycleState)
}
