import EngineModel
import Foundation

public struct RuntimeSpecification: Sendable, Equatable {
    public let containerID: ContainerID
    public let image: ImageReference
    public let command: [String]
    public let io: ContainerIOConfiguration
    public let networking: Bool
    public let hostEntries: [RuntimeHostEntry]
    public let environment: [String]?
    public let workingDirectory: String?
    public let user: String?
    public let hostname: String?
    public let mounts: [RuntimeMount]

    public init(
        containerID: ContainerID,
        image: ImageReference,
        command: [String],
        io: ContainerIOConfiguration = ContainerIOConfiguration(),
        networking: Bool = true,
        hostEntries: [RuntimeHostEntry] = [],
        environment: [String]? = nil,
        workingDirectory: String? = nil,
        user: String? = nil,
        hostname: String? = nil,
        mounts: [RuntimeMount] = []
    ) {
        self.containerID = containerID
        self.image = image
        self.command = command
        self.io = io
        self.networking = networking
        self.hostEntries = hostEntries
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.user = user
        self.hostname = hostname
        self.mounts = mounts
    }
}

/// A host-backed filesystem exposed at a validated guest path. Runtime owns
/// the native mount translation; Engine owns Docker bind/named-volume parsing.
public struct RuntimeMount: Sendable, Equatable {
    public let source: URL
    public let destination: String
    public let readOnly: Bool

    public init(source: URL, destination: String, readOnly: Bool = false) {
        self.source = source.standardizedFileURL
        self.destination = destination
        self.readOnly = readOnly
    }
}

/// A typed `/etc/hosts` entry requested by the Engine for a native container.
public struct RuntimeHostEntry: Sendable, Equatable {
    public let address: IPv4Address
    public let hostnames: [String]

    public init(address: IPv4Address, hostnames: [String]) {
        self.address = address
        self.hostnames = hostnames
    }
}

public struct RuntimeNetworkEndpoint: Sendable, Equatable {
    public let address: IPv4Address
    public let prefixLength: UInt8

    public init(address: IPv4Address, prefixLength: UInt8 = 24) {
        self.address = address
        self.prefixLength = prefixLength
    }
}

public struct RuntimeExecSpecification: Sendable, Equatable {
    public let id: ExecID
    public let containerID: ContainerID
    public let command: [String]
    public let io: ContainerIOConfiguration

    public init(id: ExecID, containerID: ContainerID, command: [String], io: ContainerIOConfiguration) {
        self.id = id
        self.containerID = containerID
        self.command = command
        self.io = io
    }
}

public struct RuntimeTerminalSize: Sendable, Equatable {
    public let columns: UInt16
    public let rows: UInt16
    public init(columns: UInt16, rows: UInt16) { self.columns = columns; self.rows = rows }
}

public protocol Runtime: Sendable {
    func prepare(_ specification: RuntimeSpecification) async throws
    func start(_ containerID: ContainerID) async throws
    func restart(_ containerID: ContainerID) async throws
    func wait(_ containerID: ContainerID) async throws -> ProcessOutput
    func outputSnapshot(for containerID: ContainerID) async throws -> [ProcessOutputChunk]
    func outputStream(for containerID: ContainerID) async throws -> AsyncStream<ProcessOutputChunk>
    func writeStdin(_ data: Data, to containerID: ContainerID) async throws
    func closeStdin(for containerID: ContainerID) async throws
    func signal(_ signal: Int32, to containerID: ContainerID) async throws
    func resize(_ size: RuntimeTerminalSize, for containerID: ContainerID) async throws
    func prepareExec(_ specification: RuntimeExecSpecification) async throws
    func startExec(_ id: ExecID) async throws
    func waitExec(_ id: ExecID) async throws -> ProcessOutput
    func execOutputStream(for id: ExecID) async throws -> AsyncStream<ProcessOutputChunk>
    func writeExecStdin(_ data: Data, to id: ExecID) async throws
    func closeExecStdin(for id: ExecID) async throws
    func resizeExec(_ id: ExecID, to size: RuntimeTerminalSize) async throws
    func stop(_ containerID: ContainerID) async throws
    func destroy(_ containerID: ContainerID) async throws
    func networkEndpoint(for containerID: ContainerID) async throws -> RuntimeNetworkEndpoint?
}

public extension Runtime {
    func restart(_ containerID: ContainerID) async throws {
        _ = containerID
        throw RuntimeError.notImplemented
    }

    func networkEndpoint(for containerID: ContainerID) async throws -> RuntimeNetworkEndpoint? {
        _ = containerID
        return nil
    }
}

public enum RuntimeError: Error, Equatable, Sendable {
    case unavailable
    case notImplemented
    case containerNotFound(ContainerID)
    case duplicateContainer(ContainerID)
}
