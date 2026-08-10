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
    public let command: [String]
    public let io: ContainerIOConfiguration
    public var state: ContainerLifecycleState
    public let createdAt: Date
    public private(set) var startedAt: Date?
    public private(set) var finishedAt: Date?
    public private(set) var exitCode: Int32?

    public init(
        id: ContainerID,
        name: ContainerName,
        image: ImageReference,
        command: [String],
        io: ContainerIOConfiguration = ContainerIOConfiguration(),
        state: ContainerLifecycleState = .created,
        createdAt: Date = .now,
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
        self.command = command
        self.io = io
        self.state = state
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.exitCode = exitCode
        try validateLifecycleMetadata()
    }

    public mutating func markRunning(at date: Date = .now) throws {
        guard state == .created || state == .exited else {
            throw ContainerStateTransitionError.cannotStart(state)
        }
        state = .running
        startedAt = date
        finishedAt = nil
        exitCode = nil
    }

    public mutating func markExited(code: Int32, at date: Date = .now) throws {
        guard state == .running else {
            throw ContainerStateTransitionError.cannotExit(state)
        }
        state = .exited
        finishedAt = date
        exitCode = code
    }

    public mutating func markDead(at date: Date = .now) throws {
        guard state == .running else {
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
        case command
        case io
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
            command: values.decode([String].self, forKey: .command),
            io: try values.decodeIfPresent(ContainerIOConfiguration.self, forKey: .io) ?? ContainerIOConfiguration(),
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
