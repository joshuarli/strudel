import EngineModel
import Foundation

/// The identifier of the one BuildKit guest owned by an engine instance.
///
/// This is deliberately narrower than an arbitrary VM name so that the value
/// can be used consistently in state, runtime adapters, and diagnostics.
public struct BuildKitVMIdentifier: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw BuildKitVMIdentifierError.empty
        }
        guard rawValue.utf8.count <= 64 else {
            throw BuildKitVMIdentifierError.tooLong
        }
        guard rawValue.unicodeScalars.allSatisfy(Self.isAllowedCharacter),
              let first = rawValue.unicodeScalars.first,
              Self.isAllowedCharacter(first),
              !Self.isSeparator(first) else {
            throw BuildKitVMIdentifierError.invalid
        }
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    private static func isAllowedCharacter(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar == "-" || scalar == "." ||
            ("A"..."Z").contains(Character(scalar)) ||
            ("a"..."z").contains(Character(scalar)) ||
            ("0"..."9").contains(Character(scalar))
    }

    private static func isSeparator(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar == "-" || scalar == "."
    }
}

public enum BuildKitVMIdentifierError: Error, Equatable, Sendable {
    case empty
    case invalid
    case tooLong
}

/// A validated filesystem path for the host Unix socket advertised to
/// Buildx's `remote` driver. The value is not a URL: its URI representation is
/// provided by `BuildKitRemoteEndpoint` so callers cannot accidentally pass a
/// TCP or arbitrary URL endpoint.
public struct BuildKitSocketPath: Hashable, Codable, Sendable, CustomStringConvertible {
    public let url: URL

    public init(path: String) throws {
        guard !path.isEmpty else {
            throw BuildKitPathError.empty
        }
        guard !path.contains("\0") else {
            throw BuildKitPathError.containsNullByte
        }
        guard path.hasPrefix("/") else {
            throw BuildKitPathError.notAbsolute
        }
        guard path != "/", !path.hasSuffix("/"), !path.contains("//") else {
            throw BuildKitPathError.nonCanonical
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.contains(where: { $0 == "." || $0 == ".." }) else {
            throw BuildKitPathError.nonCanonical
        }
        guard path.utf8.count <= Self.maximumUTF8Length else {
            throw BuildKitPathError.exceedsUnixSocketLimit(Self.maximumUTF8Length)
        }
        self.url = URL(fileURLWithPath: path, isDirectory: false)
    }

    public init(url: URL) throws {
        guard url.isFileURL, url.host == nil, url.query == nil, url.fragment == nil else {
            throw BuildKitPathError.notFileURL
        }
        try self.init(path: url.path)
    }

    public var path: String { url.path }
    public var description: String { path }

    /// Darwin's `sockaddr_un.sun_path` is 104 bytes, including its NUL
    /// terminator. Keep this limit at the typed boundary instead of allowing
    /// a later C bind call to fail after a VM has started.
    public static let maximumUTF8Length = 103

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(path: container.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(path)
    }
}

/// A validated absolute host directory used for BuildKit's persistent cache
/// and guest state. It intentionally does not require the directory to exist;
/// the runtime adapter owns creation of its configured state root.
public struct BuildKitStateDirectory: Hashable, Codable, Sendable, CustomStringConvertible {
    public let url: URL

    public init(directory: URL) throws {
        guard directory.isFileURL,
              directory.host == nil,
              directory.query == nil,
              directory.fragment == nil else {
            throw BuildKitPathError.notFileURL
        }
        let path = directory.path
        guard !path.isEmpty else {
            throw BuildKitPathError.empty
        }
        guard !path.contains("\0") else {
            throw BuildKitPathError.containsNullByte
        }
        guard path.hasPrefix("/") else {
            throw BuildKitPathError.notAbsolute
        }
        guard path != "/", !path.contains("//") else {
            throw BuildKitPathError.nonCanonical
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.contains(where: { $0 == "." || $0 == ".." }) else {
            throw BuildKitPathError.nonCanonical
        }
        self.url = URL(fileURLWithPath: path, isDirectory: true)
    }

    public init(path: String) throws {
        try self.init(directory: URL(fileURLWithPath: path, isDirectory: true))
    }

    public var path: String { url.path }
    public var description: String { path }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(path: container.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(path)
    }
}

public enum BuildKitPathError: Error, Equatable, Sendable {
    case empty
    case notAbsolute
    case notFileURL
    case containsNullByte
    case nonCanonical
    case exceedsUnixSocketLimit(Int)
}

/// The only guest architecture supported by the product contract.
public enum BuildKitGuestArchitecture: String, Codable, Equatable, Sendable {
    case arm64
}

/// The host-facing endpoint consumed by Buildx's remote driver. M7 exposes a
/// Unix socket only; adding another transport requires a new typed case and a
/// corresponding bridge implementation rather than a new URI string.
public enum BuildKitRemoteEndpoint: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    case unixSocket(BuildKitSocketPath)

    public init(unixSocket path: BuildKitSocketPath) {
        self = .unixSocket(path)
    }

    public init(uri: String) throws {
        let prefix = "unix://"
        guard uri.hasPrefix(prefix) else {
            throw BuildKitEndpointError.unsupportedScheme
        }
        let path = String(uri.dropFirst(prefix.count))
        guard path.hasPrefix("/") else {
            throw BuildKitEndpointError.missingAbsolutePath
        }
        self = .unixSocket(try BuildKitSocketPath(path: path))
    }

    public var uri: String {
        switch self {
        case .unixSocket(let path):
            return "unix://\(path.path)"
        }
    }

    public var socketPath: BuildKitSocketPath {
        switch self {
        case .unixSocket(let path):
            return path
        }
    }

    public var description: String { uri }
}

public enum BuildKitEndpointError: Error, Equatable, Sendable {
    case unsupportedScheme
    case missingAbsolutePath
}

/// Configuration shared by the guest runtime and host transport bridge. The
/// public socket is stable across a guest restart, while the state directory
/// owns the persistent BuildKit cache and VM metadata.
public struct BuildKitConfiguration: Codable, Equatable, Sendable {
    public let identifier: BuildKitVMIdentifier
    public let publicSocket: BuildKitSocketPath
    public let stateDirectory: BuildKitStateDirectory
    public let architecture: BuildKitGuestArchitecture
    public let image: ImageReference

    public static let defaultImage = ImageReference("docker.io/moby/buildkit:rootless")

    public init(
        identifier: BuildKitVMIdentifier,
        publicSocket: BuildKitSocketPath,
        stateDirectory: BuildKitStateDirectory,
        architecture: BuildKitGuestArchitecture = .arm64,
        image: ImageReference = BuildKitConfiguration.defaultImage
    ) {
        self.identifier = identifier
        self.publicSocket = publicSocket
        self.stateDirectory = stateDirectory
        self.architecture = architecture
        self.image = image.canonicalDockerReference()
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            identifier: try values.decode(BuildKitVMIdentifier.self, forKey: .identifier),
            publicSocket: try values.decode(BuildKitSocketPath.self, forKey: .publicSocket),
            stateDirectory: try values.decode(BuildKitStateDirectory.self, forKey: .stateDirectory),
            architecture: try values.decodeIfPresent(BuildKitGuestArchitecture.self, forKey: .architecture) ?? .arm64,
            image: try values.decodeIfPresent(ImageReference.self, forKey: .image) ?? Self.defaultImage
        )
    }

    private enum CodingKeys: String, CodingKey {
        case identifier
        case publicSocket
        case stateDirectory
        case architecture
        case image
    }

    public var publicEndpoint: BuildKitRemoteEndpoint {
        .unixSocket(publicSocket)
    }
}

/// A Dockerfile path relative to the build context. Keeping this separate from
/// an arbitrary filesystem path prevents a query parameter from escaping the
/// extracted context or accidentally selecting a host file.
public struct BuildKitDockerfilePath: Equatable, Sendable, Codable {
    public let rawValue: String

    public static let `default` = BuildKitDockerfilePath(rawValue: "Dockerfile")

    private init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty,
              !rawValue.contains("\0"),
              !rawValue.hasPrefix("/"),
              rawValue.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ $0 != "." && $0 != ".." && !$0.isEmpty }) else {
            throw BuildKitBuildRequestError.invalidDockerfilePath
        }
        self.rawValue = rawValue
    }
}

/// A typed build request. Dockerfile parsing, frontend options, and solving
/// remain BuildKit responsibilities; this value only carries the validated
/// context and the Engine API's frontend selections to the guest.
public struct BuildKitBuildRequest: Equatable, Sendable {
    public let contextDirectory: URL
    public let image: ImageReference
    public let dockerfile: BuildKitDockerfilePath
    public let buildArguments: [String: String]
    public let target: String?
    public let noCache: Bool

    public init(
        contextDirectory: URL,
        image: ImageReference,
        dockerfile: BuildKitDockerfilePath = .default,
        buildArguments: [String: String] = [:],
        target: String? = nil,
        noCache: Bool = false
    ) throws {
        guard contextDirectory.isFileURL,
              contextDirectory.host == nil,
              contextDirectory.query == nil,
              contextDirectory.fragment == nil else {
            throw BuildKitBuildRequestError.contextIsNotAFileURL
        }
        guard !contextDirectory.path.isEmpty, contextDirectory.path.hasPrefix("/") else {
            throw BuildKitBuildRequestError.contextIsNotAbsolute
        }
        guard !contextDirectory.path.contains("\0") else {
            throw BuildKitBuildRequestError.contextContainsNullByte
        }
        guard !image.rawValue.isEmpty else {
            throw BuildKitBuildRequestError.imageReferenceIsEmpty
        }
        guard buildArguments.keys.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
            throw BuildKitBuildRequestError.invalidBuildArgument
        }
        if let target {
            guard !target.isEmpty, !target.contains("\0") else {
                throw BuildKitBuildRequestError.invalidBuildTarget
            }
        }
        self.contextDirectory = contextDirectory
        self.image = image
        self.dockerfile = dockerfile
        self.buildArguments = buildArguments
        self.target = target
        self.noCache = noCache
    }

    public func validateContextExists(fileManager: FileManager = .default) throws {
        guard fileManager.fileExists(atPath: contextDirectory.path) else {
            throw BuildKitBuildRequestError.contextDoesNotExist
        }
        let resourceValues: URLResourceValues
        do {
            resourceValues = try contextDirectory.resourceValues(forKeys: [.isDirectoryKey])
        } catch {
            throw BuildKitBuildRequestError.contextDoesNotExist
        }
        guard resourceValues.isDirectory == true else {
            throw BuildKitBuildRequestError.contextIsNotDirectory
        }
    }
}

/// A build result is deliberately a file-backed OCI archive. The Engine can
/// stream/import it into its native OCI image store without putting the image
/// contents into a Swift `Data` value.
public struct BuildKitBuildResult: Equatable, Sendable {
    public let image: ImageReference
    public let ociArchive: URL

    public init(image: ImageReference, ociArchive: URL) throws {
        guard ociArchive.isFileURL,
              ociArchive.host == nil,
              ociArchive.query == nil,
              ociArchive.fragment == nil,
              ociArchive.path.hasPrefix("/"),
              !ociArchive.path.contains("\0") else {
            throw BuildKitBuildRequestError.outputIsNotAFileURL
        }
        self.image = image.canonicalDockerReference()
        self.ociArchive = ociArchive
    }
}

public enum BuildKitBuildRequestError: Error, Equatable, Sendable {
    case contextIsNotAFileURL
    case contextIsNotAbsolute
    case contextContainsNullByte
    case contextDoesNotExist
    case contextIsNotDirectory
    case imageReferenceIsEmpty
    case invalidDockerfilePath
    case invalidBuildArgument
    case invalidBuildTarget
    case outputIsNotAFileURL
}
