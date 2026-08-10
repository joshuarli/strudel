import Foundation

/// Resources requested when a Docker container is created.
///
/// Apple Container allocates a separate VM for each container. A missing value
/// therefore means “use Containerization's default”, while a positive value is
/// a create-time VM allocation. These values are persisted because a daemon
/// restart must reconstruct the same native guest rather than silently falling
/// back to different resources.
public struct ContainerResourceConfiguration: Codable, Equatable, Sendable {
    public let memoryInBytes: UInt64?
    public let cpus: Int?
    public let nanoCPUs: Int64?

    public init(memoryInBytes: UInt64? = nil, cpus: Int? = nil, nanoCPUs: Int64? = nil) {
        self.memoryInBytes = memoryInBytes
        self.cpus = cpus
        self.nanoCPUs = nanoCPUs
    }
}

public enum ContainerLogDriver: String, Codable, Equatable, Sendable {
    case jsonFile
    case none
}

public enum ContainerRestartPolicyName: String, Codable, Equatable, Sendable {
    case no
    case always
    case unlessStopped
    case onFailure

    public var dockerName: String {
        switch self {
        case .no: "no"
        case .always: "always"
        case .unlessStopped: "unless-stopped"
        case .onFailure: "on-failure"
        }
    }
}

/// The restart policy persisted with a container. VM resources are immutable
/// after creation, but restart policy is an Engine-owned lifecycle policy.
public struct ContainerRestartPolicy: Codable, Equatable, Sendable {
    public let name: ContainerRestartPolicyName
    public let maximumRetryCount: Int

    public init(
        name: ContainerRestartPolicyName = .no,
        maximumRetryCount: Int = 0
    ) {
        self.name = name
        self.maximumRetryCount = maximumRetryCount
    }

    public func shouldRestart(exitCode: Int32, attempt: Int) -> Bool {
        switch name {
        case .no:
            false
        case .always, .unlessStopped:
            true
        case .onFailure:
            exitCode != 0 && (maximumRetryCount == 0 || attempt <= maximumRetryCount)
        }
    }
}
