import Foundation
import EngineModel

// MARK: - Image identifiers

/// A Docker image reference as it appears on the Engine API wire.
///
/// `ImageReference` is the state/runtime representation and intentionally
/// preserves the original string. This wrapper adds the validation required at
/// an HTTP boundary and encodes as the Docker string, rather than as the
/// model's synthesized object representation.
public struct DockerImageReference: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty,
              rawValue == rawValue.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 0x20 || $0.value == 0x7f
              }) else {
            throw DockerImageAPIError.invalidReference(rawValue)
        }
        guard !rawValue.hasPrefix("/"), !rawValue.hasSuffix("/"), !rawValue.contains("//") else {
            throw DockerImageAPIError.invalidReference(rawValue)
        }
        guard rawValue.filter({ $0 == "@" }).count <= 1,
              !rawValue.hasSuffix("@") else {
            throw DockerImageAPIError.invalidReference(rawValue)
        }
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        try self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
    public var engineReference: ImageReference { ImageReference(rawValue) }
    public var containsDigest: Bool { rawValue.contains("@") }

    /// A tag is present only when the colon is in the final path component.
    /// This preserves registry ports such as `localhost:5000/example/image`.
    public var containsTag: Bool {
        guard !containsDigest else { return false }
        let finalComponent = rawValue.split(separator: "/").last.map(String.init) ?? ""
        return finalComponent.contains(":")
    }
}

public struct DockerImageRepository: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        let reference = try DockerImageReference(rawValue)
        guard !reference.containsDigest, !reference.containsTag else {
            throw DockerImageAPIError.invalidRepository(rawValue)
        }
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        try self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

public struct DockerImageTag: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        let scalars = Array(rawValue.unicodeScalars)
        guard !scalars.isEmpty, scalars.count <= 128 else {
            throw DockerImageAPIError.invalidTag(rawValue)
        }
        guard Self.isTagStart(scalars[0]), scalars.dropFirst().allSatisfy(Self.isTagContinuation) else {
            throw DockerImageAPIError.invalidTag(rawValue)
        }
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        try self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    private static func isTagStart(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value == 95 || scalar.value >= 48 && scalar.value <= 57 || scalar.value >= 65 && scalar.value <= 90 || scalar.value >= 97 && scalar.value <= 122
    }

    private static func isTagContinuation(_ scalar: Unicode.Scalar) -> Bool {
        isTagStart(scalar) || scalar.value == 45 || scalar.value == 46
    }
}

public struct DockerImageDigest: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        let components = rawValue.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard components.count == 2,
              !components[0].isEmpty,
              !components[1].isEmpty,
              components[0].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "+" || $0 == "." || $0 == "-" }),
              components[1].allSatisfy({ $0.isHexDigit }) else {
            throw DockerImageAPIError.invalidDigest(rawValue)
        }
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        try self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// A platform value used by image pull requests and manifest descriptors.
public struct DockerImagePlatform: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let os: String
    public let architecture: String
    public let variant: String?
    public let osVersion: String?
    public let osFeatures: [String]

    public init(
        os: String,
        architecture: String,
        variant: String? = nil,
        osVersion: String? = nil,
        osFeatures: [String] = []
    ) throws {
        guard !os.isEmpty, !architecture.isEmpty,
              !os.contains(where: { $0.isWhitespace }),
              !architecture.contains(where: { $0.isWhitespace }) else {
            throw DockerImageAPIError.invalidPlatform("\(os)/\(architecture)")
        }
        self.os = os
        self.architecture = architecture
        self.variant = variant
        self.osVersion = osVersion
        self.osFeatures = osFeatures
    }

    public init(_ rawValue: String) throws {
        let components = rawValue.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.count == 2 || components.count == 3 else {
            throw DockerImageAPIError.invalidPlatform(rawValue)
        }
        try self.init(os: components[0], architecture: components[1], variant: components.count == 3 ? components[2] : nil)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        os = try values.decode(String.self, forKey: .os)
        architecture = try values.decode(String.self, forKey: .architecture)
        variant = try values.decodeIfPresent(String.self, forKey: .variant)
        osVersion = try values.decodeIfPresent(String.self, forKey: .osVersion)
        osFeatures = try values.decodeIfPresent([String].self, forKey: .osFeatures) ?? []
        guard !os.isEmpty, !architecture.isEmpty else {
            throw DockerImageAPIError.invalidPlatform("\(os)/\(architecture)")
        }
    }

    public var description: String {
        [os, architecture, variant].compactMap { $0 }.joined(separator: "/")
    }

    /// The runtime pulls only the current Linux ARM64 platform.
    public func validateForCurrentRuntime() throws {
        guard os == "linux", architecture == "arm64", variant == nil || variant == "v8" else {
            throw DockerImageAPIError.unsupportedPlatform(self)
        }
        guard osVersion == nil, osFeatures.isEmpty else {
            throw DockerImageAPIError.unsupportedPlatform(self)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case os
        case architecture
        case variant
        case osVersion = "os.version"
        case osFeatures = "os.features"
    }
}

// MARK: - Media and runtime capability boundaries

public struct DockerImageMediaType: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty,
              rawValue == rawValue.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 0x20 || $0.value == 0x7f
              }),
              rawValue.contains("/") else {
            throw DockerImageAPIError.invalidMediaType(rawValue)
        }
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        try self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    public static let ociIndex = try! Self("application/vnd.oci.image.index.v1+json")
    public static let dockerManifestList = try! Self("application/vnd.docker.distribution.manifest.list.v2+json")
    public static let ociManifest = try! Self("application/vnd.oci.image.manifest.v1+json")
    public static let dockerManifest = try! Self("application/vnd.docker.distribution.manifest.v2+json")
    public static let ociConfig = try! Self("application/vnd.oci.image.config.v1+json")
    public static let dockerConfig = try! Self("application/vnd.docker.container.image.v1+json")
}

public enum DockerImageArchiveFormat: Equatable, Hashable, Sendable {
    case dockerSaveTar
    case ociImageLayoutTar
    case other(DockerImageMediaType)

    public init(mediaType: DockerImageMediaType) {
        switch mediaType.rawValue {
        case "application/x-tar": self = .dockerSaveTar
        case "application/vnd.oci.image.layout.v1+tar": self = .ociImageLayoutTar
        default: self = .other(mediaType)
        }
    }

    public var mediaType: DockerImageMediaType {
        switch self {
        case .dockerSaveTar: .init(unchecked: "application/x-tar")
        case .ociImageLayoutTar: .init(unchecked: "application/vnd.oci.image.layout.v1+tar")
        case .other(let mediaType): mediaType
        }
    }

    public var description: String { mediaType.rawValue }
}

extension DockerImageArchiveFormat: Codable {
    public init(from decoder: any Decoder) throws {
        let mediaType = try DockerImageMediaType(from: decoder)
        self.init(mediaType: mediaType)
    }

    public func encode(to encoder: any Encoder) throws {
        try mediaType.encode(to: encoder)
    }
}

public enum DockerImageRuntimeOperation: String, Codable, Equatable, Sendable {
    case list
    case inspect
    case create
    case delete
    case tag
    case get
    case load
}

public enum DockerImageUnsupportedReason: String, Codable, Equatable, Sendable {
    case archiveExportRequiresAdapter
    /// Legacy decoding value; Docker save archive import is implemented by
    /// `EngineImageStore.importDockerArchive`.
    case archiveImportRequiresAdapter
    case imageStoreTagAdapterMissing
    case imageInspectionAdapterMissing
    case registryAuthenticationNotWired
    case sharedSizeNotAvailable
    case listFilterNotAvailable
    case deleteOptionNotAvailable
}

public enum DockerImageListFilter: String, Codable, Equatable, Sendable {
    case dangling
    case label
    case reference
    case before
    case since
    case until
}

public enum DockerImageDeleteOption: String, Codable, Equatable, Sendable {
    case force
    case noPrune
}

public enum DockerImageAPIError: Error, Equatable, Sendable {
    case invalidReference(String)
    case invalidRepository(String)
    case invalidTag(String)
    case invalidDigest(String)
    case invalidRegistryAuth
    case invalidCreateSource(String)
    case invalidPlatform(String)
    case unsupportedPlatform(DockerImagePlatform)
    case invalidMediaType(String)
    case unsupportedArchiveMediaType(DockerImageArchiveFormat)
    case missingImageReference
    case emptyImageSet
    case conflictingImageSources
    case unsupportedCreateSource(DockerImageCreateSource)
    case unsupportedOperation(DockerImageRuntimeOperation, DockerImageUnsupportedReason)
    case unsupportedListFilter(DockerImageListFilter)
    case unsupportedDeleteOption(DockerImageDeleteOption)
    case invalidArchiveContentType

    public var message: String {
        switch self {
        case .invalidReference(let reference): "invalid image reference: \(reference)"
        case .invalidRepository(let repository): "invalid image repository: \(repository)"
        case .invalidTag(let tag): "invalid image tag: \(tag)"
        case .invalidDigest(let digest): "invalid image digest: \(digest)"
        case .invalidRegistryAuth: "invalid X-Registry-Auth value"
        case .invalidCreateSource(let source): "invalid image create source: \(source)"
        case .invalidPlatform(let platform): "invalid image platform: \(platform)"
        case .unsupportedPlatform(let platform): "image platform \(platform) is not supported; only linux/arm64 is available"
        case .invalidMediaType(let mediaType): "invalid image media type: \(mediaType)"
        case .unsupportedArchiveMediaType(let format): "image archive media type \(format) is not supported"
        case .missingImageReference: "an image reference is required"
        case .emptyImageSet: "at least one image reference is required"
        case .conflictingImageSources: "image create request contains conflicting sources"
        case .unsupportedCreateSource(let source): "image create source \(source.description) is not supported"
        case .unsupportedOperation(let operation, let reason): "image operation \(operation.rawValue) is not available (\(reason.rawValue))"
        case .unsupportedListFilter(let filter): "image list filter \(filter.rawValue) is not available"
        case .unsupportedDeleteOption(let option): "image delete option \(option.rawValue) is not available"
        case .invalidArchiveContentType: "an image archive content type is required"
        }
    }
}

// MARK: - Image endpoint requests

public struct DockerImageListFilters: Codable, Equatable, Sendable {
    public let dangling: Bool?
    public let labels: [DockerImageLabelSelector]
    public let references: [DockerImageReference]
    public let before: [DockerImageReference]
    public let since: [DockerImageReference]
    public let until: [DockerImageReference]

    public init(
        dangling: Bool? = nil,
        labels: [DockerImageLabelSelector] = [],
        references: [DockerImageReference] = [],
        before: [DockerImageReference] = [],
        since: [DockerImageReference] = [],
        until: [DockerImageReference] = []
    ) {
        self.dangling = dangling
        self.labels = labels
        self.references = references
        self.before = before
        self.since = since
        self.until = until
    }

    public func validateForCurrentRuntime() throws {
        if dangling != nil { throw DockerImageAPIError.unsupportedListFilter(.dangling) }
        if !labels.isEmpty { throw DockerImageAPIError.unsupportedListFilter(.label) }
        if !references.isEmpty { throw DockerImageAPIError.unsupportedListFilter(.reference) }
        if !before.isEmpty { throw DockerImageAPIError.unsupportedListFilter(.before) }
        if !since.isEmpty { throw DockerImageAPIError.unsupportedListFilter(.since) }
        if !until.isEmpty { throw DockerImageAPIError.unsupportedListFilter(.until) }
    }

    private enum CodingKeys: String, CodingKey {
        case dangling
        case labels = "label"
        case references = "reference"
        case before
        case since
        case until
    }
}

public struct DockerImageListRequest: Codable, Equatable, Sendable {
    public let all: Bool
    public let filters: DockerImageListFilters
    public let sharedSize: Bool
    public let digests: Bool

    public init(
        all: Bool = false,
        filters: DockerImageListFilters = DockerImageListFilters(),
        sharedSize: Bool = false,
        digests: Bool = false
    ) {
        self.all = all
        self.filters = filters
        self.sharedSize = sharedSize
        self.digests = digests
    }

    public func validateForCurrentRuntime() throws {
        try filters.validateForCurrentRuntime()
        guard !sharedSize else {
            throw DockerImageAPIError.unsupportedOperation(.list, .sharedSizeNotAvailable)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case all
        case filters
        case sharedSize = "shared-size"
        case digests
    }
}

public enum DockerImageCreateSource: Equatable, Sendable, CustomStringConvertible {
    case registry
    case clientArchive
    case remoteURL(URL)

    public var description: String {
        switch self {
        case .registry: "registry"
        case .clientArchive: "client archive"
        case .remoteURL(let url): url.absoluteString
        }
    }
}

extension DockerImageCreateSource: Codable {
    public init(from decoder: any Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = try Self.from(rawValue: rawValue)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .registry: try container.encode("")
        case .clientArchive: try container.encode("-")
        case .remoteURL(let url): try container.encode(url.absoluteString)
        }
    }

    fileprivate static func from(rawValue: String) throws -> Self {
        if rawValue == "-" { return .clientArchive }
        guard let url = URL(string: rawValue), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            throw DockerImageAPIError.invalidCreateSource(rawValue)
        }
        return .remoteURL(url)
    }
}

public struct DockerRegistryAuth: Codable, Equatable, Sendable {
    public let encodedValue: String

    public init(_ encodedValue: String) throws {
        guard !encodedValue.isEmpty, Data(base64Encoded: encodedValue) != nil else {
            throw DockerImageAPIError.invalidRegistryAuth
        }
        self.encodedValue = encodedValue
    }

    public init(from decoder: any Decoder) throws {
        try self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(encodedValue)
    }

    /// Docker CLI sends an auth header even when no registry credentials exist.
    /// The header is a base64-encoded empty auth config (or an empty `auths`
    /// map), which is materially different from credentials that this runtime
    /// does not yet forward to Containerization.ImageStore.
    public var isAnonymous: Bool {
        guard let data = Data(base64Encoded: encodedValue),
              let object = try? JSONSerialization.jsonObject(with: data),
              let values = object as? [String: Any] else {
            return false
        }
        guard !values.isEmpty else { return true }

        let knownEmptyFields = Set([
            "username", "password", "email", "serveraddress", "auth",
            "identitytoken", "registrytoken"
        ])
        return values.allSatisfy { key, value in
            if key == "auths" {
                return (value as? [String: Any])?.isEmpty == true
            }
            guard knownEmptyFields.contains(key) else { return false }
            return (value as? String)?.isEmpty == true
        }
    }
}

public struct DockerImageCreateRequest: Codable, Equatable, Sendable {
    public let fromImage: DockerImageReference?
    public let tag: DockerImageTag?
    public let platform: DockerImagePlatform?
    public let source: DockerImageCreateSource
    public let registryAuth: DockerRegistryAuth?

    public init(
        fromImage: DockerImageReference?,
        tag: DockerImageTag? = nil,
        platform: DockerImagePlatform? = nil,
        source: DockerImageCreateSource = .registry,
        registryAuth: DockerRegistryAuth? = nil
    ) {
        self.fromImage = fromImage
        self.tag = tag
        self.platform = platform
        self.source = source
        self.registryAuth = registryAuth
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fromImage = try values.decodeIfPresent(DockerImageReference.self, forKey: .fromImage)
        tag = try values.decodeIfPresent(DockerImageTag.self, forKey: .tag)
        if let rawPlatform = try values.decodeIfPresent(String.self, forKey: .platform) {
            platform = try DockerImagePlatform(rawPlatform)
        } else {
            platform = nil
        }
        registryAuth = try values.decodeIfPresent(DockerRegistryAuth.self, forKey: .registryAuth)

        if let fromSource = try values.decodeIfPresent(String.self, forKey: .fromSource), !fromSource.isEmpty {
            source = try DockerImageCreateSource.from(rawValue: fromSource)
        } else {
            source = .registry
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(fromImage, forKey: .fromImage)
        try values.encodeIfPresent(tag, forKey: .tag)
        try values.encodeIfPresent(platform?.description, forKey: .platform)
        try values.encodeIfPresent(registryAuth, forKey: .registryAuth)
        switch source {
        case .registry:
            break
        case .clientArchive:
            try values.encode("-", forKey: .fromSource)
        case .remoteURL(let url):
            try values.encode(url.absoluteString, forKey: .fromSource)
        }
    }

    public func validate() throws {
        switch source {
        case .registry:
            guard fromImage != nil else { throw DockerImageAPIError.missingImageReference }
        case .clientArchive, .remoteURL:
            guard fromImage == nil else { throw DockerImageAPIError.conflictingImageSources }
            throw DockerImageAPIError.unsupportedCreateSource(source)
        }
        if let image = fromImage, image.containsDigest, tag != nil {
            throw DockerImageAPIError.conflictingImageSources
        }
    }

    public func validateForCurrentRuntime() throws {
        try validate()
        if let platform { try platform.validateForCurrentRuntime() }
        if let registryAuth, !registryAuth.isAnonymous {
            throw DockerImageAPIError.unsupportedOperation(.create, .registryAuthenticationNotWired)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case fromImage = "fromImage"
        case tag
        case platform
        case fromSource = "fromSrc"
        case registryAuth = "X-Registry-Auth"
    }
}

public struct DockerImageInspectRequest: Codable, Equatable, Sendable {
    public let reference: DockerImageReference

    public init(reference: DockerImageReference) {
        self.reference = reference
    }
}

public struct DockerImageDeleteRequest: Codable, Equatable, Sendable {
    public let reference: DockerImageReference
    public let force: Bool
    public let noPrune: Bool

    public init(reference: DockerImageReference, force: Bool = false, noPrune: Bool = false) {
        self.reference = reference
        self.force = force
        self.noPrune = noPrune
    }

    public func validateForCurrentRuntime() throws {
        if force { throw DockerImageAPIError.unsupportedDeleteOption(.force) }
        if noPrune { throw DockerImageAPIError.unsupportedDeleteOption(.noPrune) }
    }

    private enum CodingKeys: String, CodingKey {
        case reference
        case force
        case noPrune = "noprune"
    }
}

public struct DockerImageTagRequest: Codable, Equatable, Sendable {
    public let source: DockerImageReference
    public let repository: DockerImageRepository
    public let tag: DockerImageTag
    public let force: Bool

    public init(source: DockerImageReference, repository: DockerImageRepository, tag: DockerImageTag, force: Bool = false) {
        self.source = source
        self.repository = repository
        self.tag = tag
        self.force = force
    }

    public func validateForCurrentRuntime() throws {
        // Containerization.ImageStore performs an atomic reference update for
        // this operation. Docker's `force` flag therefore does not require a
        // separate overwrite path at this boundary.
    }

    private enum CodingKeys: String, CodingKey {
        case source
        case repository = "repo"
        case tag
        case force
    }
}

public struct DockerImageGetRequest: Codable, Equatable, Sendable {
    public let references: [DockerImageReference]
    public let archiveFormat: DockerImageArchiveFormat

    public init(references: [DockerImageReference], archiveFormat: DockerImageArchiveFormat = .dockerSaveTar) {
        self.references = references
        self.archiveFormat = archiveFormat
    }

    public func validate() throws {
        guard !references.isEmpty else { throw DockerImageAPIError.emptyImageSet }
        guard archiveFormat == .dockerSaveTar else {
            throw DockerImageAPIError.unsupportedArchiveMediaType(archiveFormat)
        }
    }

    public func validateForCurrentRuntime() throws {
        try validate()
        throw DockerImageAPIError.unsupportedOperation(.get, .archiveExportRequiresAdapter)
    }

    private enum CodingKeys: String, CodingKey {
        case references = "names"
        case archiveFormat = "mediaType"
    }
}

public struct DockerImageLoadRequest: Codable, Equatable, Sendable {
    public let quiet: Bool
    public let archiveFormat: DockerImageArchiveFormat

    public init(quiet: Bool = false, archiveFormat: DockerImageArchiveFormat) {
        self.quiet = quiet
        self.archiveFormat = archiveFormat
    }

    public func validate() throws {
        guard archiveFormat == .dockerSaveTar else {
            throw DockerImageAPIError.unsupportedArchiveMediaType(archiveFormat)
        }
    }

    public func validateForCurrentRuntime() throws {
        try validate()
    }

    private enum CodingKeys: String, CodingKey {
        case quiet
        case archiveFormat = "mediaType"
    }
}

// MARK: - Image endpoint responses

public struct DockerImageDescriptor: Codable, Equatable, Sendable {
    public let mediaType: DockerImageMediaType
    public let digest: DockerImageDigest
    public let size: Int64
    public let urls: [URL]
    public let annotations: [String: String]
    public let platform: DockerImagePlatform?
    public let artifactType: DockerImageMediaType?

    public init(
        mediaType: DockerImageMediaType,
        digest: DockerImageDigest,
        size: Int64,
        urls: [URL] = [],
        annotations: [String: String] = [:],
        platform: DockerImagePlatform? = nil,
        artifactType: DockerImageMediaType? = nil
    ) {
        self.mediaType = mediaType
        self.digest = digest
        self.size = size
        self.urls = urls
        self.annotations = annotations
        self.platform = platform
        self.artifactType = artifactType
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mediaType = try values.decode(DockerImageMediaType.self, forKey: .mediaType)
        digest = try values.decode(DockerImageDigest.self, forKey: .digest)
        size = try values.decode(Int64.self, forKey: .size)
        urls = try values.decodeIfPresent([URL].self, forKey: .urls) ?? []
        annotations = try values.decodeIfPresent([String: String].self, forKey: .annotations) ?? [:]
        platform = try values.decodeIfPresent(DockerImagePlatform.self, forKey: .platform)
        artifactType = try values.decodeIfPresent(DockerImageMediaType.self, forKey: .artifactType)
    }

    private enum CodingKeys: String, CodingKey {
        case mediaType
        case digest
        case size
        case urls = "URLs"
        case annotations
        case platform
        case artifactType
    }
}

public struct DockerImageManifestSummary: Codable, Equatable, Sendable {
    public let id: DockerImageDigest
    public let descriptor: DockerImageDescriptor
    public let available: Bool
    public let tags: [DockerImageReference]
    public let size: Int64

    public init(
        id: DockerImageDigest,
        descriptor: DockerImageDescriptor,
        available: Bool,
        tags: [DockerImageReference] = [],
        size: Int64 = 0
    ) {
        self.id = id
        self.descriptor = descriptor
        self.available = available
        self.tags = tags
        self.size = size
    }

    private enum CodingKeys: String, CodingKey {
        case id = "ID"
        case descriptor = "Descriptor"
        case available = "Available"
        case tags = "Tags"
        case size = "Size"
    }
}

public struct DockerImageSummary: Codable, Equatable, Sendable {
    public let id: DockerImageDigest
    public let parentID: DockerImageDigest?
    public let repoTags: [DockerImageReference]
    public let repoDigests: [DockerImageReference]
    public let created: Int64
    public let size: Int64
    public let sharedSize: Int64
    public let virtualSize: Int64?
    public let labels: [String: String]
    public let containers: Int64
    public let manifests: [DockerImageManifestSummary]

    public init(
        id: DockerImageDigest,
        parentID: DockerImageDigest? = nil,
        repoTags: [DockerImageReference] = [],
        repoDigests: [DockerImageReference] = [],
        created: Int64,
        size: Int64,
        sharedSize: Int64 = -1,
        virtualSize: Int64? = nil,
        labels: [String: String] = [:],
        containers: Int64 = -1,
        manifests: [DockerImageManifestSummary] = []
    ) {
        self.id = id
        self.parentID = parentID
        self.repoTags = repoTags
        self.repoDigests = repoDigests
        self.created = created
        self.size = size
        self.sharedSize = sharedSize
        self.virtualSize = virtualSize
        self.labels = labels
        self.containers = containers
        self.manifests = manifests
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(DockerImageDigest.self, forKey: .id)
        parentID = try values.decodeEmptyStringAsNil(forKey: .parentID)
        repoTags = try values.decodeIfPresent([DockerImageReference].self, forKey: .repoTags) ?? []
        repoDigests = try values.decodeIfPresent([DockerImageReference].self, forKey: .repoDigests) ?? []
        created = try values.decode(Int64.self, forKey: .created)
        size = try values.decode(Int64.self, forKey: .size)
        sharedSize = try values.decodeIfPresent(Int64.self, forKey: .sharedSize) ?? -1
        virtualSize = try values.decodeIfPresent(Int64.self, forKey: .virtualSize)
        labels = try values.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        containers = try values.decodeIfPresent(Int64.self, forKey: .containers) ?? -1
        manifests = try values.decodeIfPresent([DockerImageManifestSummary].self, forKey: .manifests) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case id = "Id"
        case parentID = "ParentId"
        case repoTags = "RepoTags"
        case repoDigests = "RepoDigests"
        case created = "Created"
        case size = "Size"
        case sharedSize = "SharedSize"
        case virtualSize = "VirtualSize"
        case labels = "Labels"
        case containers = "Containers"
        case manifests = "Manifests"
    }
}

public struct DockerImageConfig: Codable, Equatable, Sendable {
    public let hostname: String?
    public let domainname: String?
    public let user: String?
    public let attachStdin: Bool
    public let attachStdout: Bool
    public let attachStderr: Bool
    public let tty: Bool
    public let openStdin: Bool
    public let stdinOnce: Bool
    public let env: [String]
    public let cmd: [String]
    public let image: DockerImageReference?
    public let workingDir: String?
    public let entrypoint: [String]
    public let onBuild: [String]
    public let labels: [String: String]
    public let stopSignal: String?
    public let stopTimeout: Int?
    public let shell: [String]

    public init(
        hostname: String? = nil,
        domainname: String? = nil,
        user: String? = nil,
        attachStdin: Bool = false,
        attachStdout: Bool = false,
        attachStderr: Bool = false,
        tty: Bool = false,
        openStdin: Bool = false,
        stdinOnce: Bool = false,
        env: [String] = [],
        cmd: [String] = [],
        image: DockerImageReference? = nil,
        workingDir: String? = nil,
        entrypoint: [String] = [],
        onBuild: [String] = [],
        labels: [String: String] = [:],
        stopSignal: String? = nil,
        stopTimeout: Int? = nil,
        shell: [String] = []
    ) {
        self.hostname = hostname
        self.domainname = domainname
        self.user = user
        self.attachStdin = attachStdin
        self.attachStdout = attachStdout
        self.attachStderr = attachStderr
        self.tty = tty
        self.openStdin = openStdin
        self.stdinOnce = stdinOnce
        self.env = env
        self.cmd = cmd
        self.image = image
        self.workingDir = workingDir
        self.entrypoint = entrypoint
        self.onBuild = onBuild
        self.labels = labels
        self.stopSignal = stopSignal
        self.stopTimeout = stopTimeout
        self.shell = shell
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        hostname = try values.decodeIfPresent(String.self, forKey: .hostname)
        domainname = try values.decodeIfPresent(String.self, forKey: .domainname)
        user = try values.decodeIfPresent(String.self, forKey: .user)
        attachStdin = try values.decodeIfPresent(Bool.self, forKey: .attachStdin) ?? false
        attachStdout = try values.decodeIfPresent(Bool.self, forKey: .attachStdout) ?? false
        attachStderr = try values.decodeIfPresent(Bool.self, forKey: .attachStderr) ?? false
        tty = try values.decodeIfPresent(Bool.self, forKey: .tty) ?? false
        openStdin = try values.decodeIfPresent(Bool.self, forKey: .openStdin) ?? false
        stdinOnce = try values.decodeIfPresent(Bool.self, forKey: .stdinOnce) ?? false
        env = try values.decodeIfPresent([String].self, forKey: .env) ?? []
        cmd = try values.decodeIfPresent([String].self, forKey: .cmd) ?? []
        if let rawImage = try values.decodeIfPresent(String.self, forKey: .image), !rawImage.isEmpty {
            image = try DockerImageReference(rawImage)
        } else {
            image = nil
        }
        workingDir = try values.decodeIfPresent(String.self, forKey: .workingDir)
        entrypoint = try values.decodeIfPresent([String].self, forKey: .entrypoint) ?? []
        onBuild = try values.decodeIfPresent([String].self, forKey: .onBuild) ?? []
        labels = try values.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        stopSignal = try values.decodeIfPresent(String.self, forKey: .stopSignal)
        stopTimeout = try values.decodeIfPresent(Int.self, forKey: .stopTimeout)
        shell = try values.decodeIfPresent([String].self, forKey: .shell) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case hostname = "Hostname"
        case domainname = "Domainname"
        case user = "User"
        case attachStdin = "AttachStdin"
        case attachStdout = "AttachStdout"
        case attachStderr = "AttachStderr"
        case tty = "Tty"
        case openStdin = "OpenStdin"
        case stdinOnce = "StdinOnce"
        case env = "Env"
        case cmd = "Cmd"
        case image = "Image"
        case workingDir = "WorkingDir"
        case entrypoint = "Entrypoint"
        case onBuild = "OnBuild"
        case labels = "Labels"
        case stopSignal = "StopSignal"
        case stopTimeout = "StopTimeout"
        case shell = "Shell"
    }
}

public struct DockerImageRootFS: Codable, Equatable, Sendable {
    public let type: String
    public let layers: [DockerImageDigest]
    public let baseLayer: DockerImageDigest?

    public init(type: String = "layers", layers: [DockerImageDigest], baseLayer: DockerImageDigest? = nil) {
        self.type = type
        self.layers = layers
        self.baseLayer = baseLayer
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        type = try values.decodeIfPresent(String.self, forKey: .type) ?? "layers"
        layers = try values.decodeIfPresent([DockerImageDigest].self, forKey: .layers) ?? []
        baseLayer = try values.decodeEmptyStringAsNil(forKey: .baseLayer)
    }

    private enum CodingKeys: String, CodingKey {
        case type = "Type"
        case layers = "Layers"
        case baseLayer = "BaseLayer"
    }
}

public struct DockerImageGraphDriver: Codable, Equatable, Sendable {
    public let name: String
    public let data: [String: String]

    public init(name: String, data: [String: String] = [:]) {
        self.name = name
        self.data = data
    }

    private enum CodingKeys: String, CodingKey {
        case name = "Name"
        case data = "Data"
    }
}

public struct DockerImageInspection: Codable, Equatable, Sendable {
    public let id: DockerImageDigest
    public let parent: DockerImageDigest?
    public let repoTags: [DockerImageReference]
    public let repoDigests: [DockerImageReference]
    public let created: String
    public let container: String?
    public let containerConfig: DockerImageConfig?
    public let dockerVersion: String?
    public let author: String?
    public let config: DockerImageConfig?
    public let architecture: String
    public let os: String
    public let osVersion: String?
    public let size: Int64
    public let virtualSize: Int64?
    public let graphDriver: DockerImageGraphDriver?
    public let rootFS: DockerImageRootFS?
    public let metadata: DockerImageMetadata?

    public init(
        id: DockerImageDigest,
        created: String,
        architecture: String,
        os: String,
        parent: DockerImageDigest? = nil,
        repoTags: [DockerImageReference] = [],
        repoDigests: [DockerImageReference] = [],
        container: String? = nil,
        containerConfig: DockerImageConfig? = nil,
        dockerVersion: String? = nil,
        author: String? = nil,
        config: DockerImageConfig? = nil,
        osVersion: String? = nil,
        size: Int64 = 0,
        virtualSize: Int64? = nil,
        graphDriver: DockerImageGraphDriver? = nil,
        rootFS: DockerImageRootFS? = nil,
        metadata: DockerImageMetadata? = nil
    ) {
        self.id = id
        self.parent = parent
        self.repoTags = repoTags
        self.repoDigests = repoDigests
        self.created = created
        self.container = container
        self.containerConfig = containerConfig
        self.dockerVersion = dockerVersion
        self.author = author
        self.config = config
        self.architecture = architecture
        self.os = os
        self.osVersion = osVersion
        self.size = size
        self.virtualSize = virtualSize
        self.graphDriver = graphDriver
        self.rootFS = rootFS
        self.metadata = metadata
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(DockerImageDigest.self, forKey: .id)
        parent = try values.decodeEmptyStringAsNil(forKey: .parent)
        repoTags = try values.decodeIfPresent([DockerImageReference].self, forKey: .repoTags) ?? []
        repoDigests = try values.decodeIfPresent([DockerImageReference].self, forKey: .repoDigests) ?? []
        created = try values.decode(String.self, forKey: .created)
        container = try values.decodeIfPresent(String.self, forKey: .container)
        containerConfig = try values.decodeIfPresent(DockerImageConfig.self, forKey: .containerConfig)
        dockerVersion = try values.decodeIfPresent(String.self, forKey: .dockerVersion)
        author = try values.decodeIfPresent(String.self, forKey: .author)
        config = try values.decodeIfPresent(DockerImageConfig.self, forKey: .config)
        architecture = try values.decode(String.self, forKey: .architecture)
        os = try values.decode(String.self, forKey: .os)
        osVersion = try values.decodeIfPresent(String.self, forKey: .osVersion)
        size = try values.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        virtualSize = try values.decodeIfPresent(Int64.self, forKey: .virtualSize)
        graphDriver = try values.decodeIfPresent(DockerImageGraphDriver.self, forKey: .graphDriver)
        rootFS = try values.decodeIfPresent(DockerImageRootFS.self, forKey: .rootFS)
        metadata = try values.decodeIfPresent(DockerImageMetadata.self, forKey: .metadata)
    }

    private enum CodingKeys: String, CodingKey {
        case id = "Id"
        case parent = "Parent"
        case repoTags = "RepoTags"
        case repoDigests = "RepoDigests"
        case created = "Created"
        case container = "Container"
        case containerConfig = "ContainerConfig"
        case dockerVersion = "DockerVersion"
        case author = "Author"
        case config = "Config"
        case architecture = "Architecture"
        case os = "Os"
        case osVersion = "OsVersion"
        case size = "Size"
        case virtualSize = "VirtualSize"
        case graphDriver = "GraphDriver"
        case rootFS = "RootFS"
        case metadata = "Metadata"
    }
}

public struct DockerImageMetadata: Codable, Equatable, Sendable {
    public let lastTagTime: String?

    public init(lastTagTime: String? = nil) {
        self.lastTagTime = lastTagTime
    }

    private enum CodingKeys: String, CodingKey {
        case lastTagTime = "LastTagTime"
    }
}

public struct DockerImageDeleteResponse: Codable, Equatable, Sendable {
    public let deleted: DockerImageReference?
    public let untagged: DockerImageReference?

    public init(deleted: DockerImageReference) {
        self.deleted = deleted
        self.untagged = nil
    }

    public init(untagged: DockerImageReference) {
        self.deleted = nil
        self.untagged = untagged
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deleted = try values.decodeIfPresent(DockerImageReference.self, forKey: .deleted)
        untagged = try values.decodeIfPresent(DockerImageReference.self, forKey: .untagged)
        guard (deleted == nil) != (untagged == nil) else {
            throw DockerImageAPIError.invalidReference("image delete response")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case deleted = "Deleted"
        case untagged = "Untagged"
    }
}

/// Docker image load is a streamed JSON response. A tar body is deliberately
/// not represented here: buffering an archive in a Codable DTO would violate
/// the Engine's streaming contract.
public struct DockerImageLoadProgress: Codable, Equatable, Sendable {
    public let status: String?
    public let stream: String?
    public let id: DockerImageReference?
    public let progressDetail: DockerProgressDetail?
    public let error: String?
    public let errorDetail: DockerImageErrorDetail?

    public init(
        status: String? = nil,
        stream: String? = nil,
        id: DockerImageReference? = nil,
        progressDetail: DockerProgressDetail? = nil,
        error: String? = nil,
        errorDetail: DockerImageErrorDetail? = nil
    ) {
        self.status = status
        self.stream = stream
        self.id = id
        self.progressDetail = progressDetail
        self.error = error
        self.errorDetail = errorDetail
    }

    private enum CodingKeys: String, CodingKey {
        case status
        case stream
        case id
        case progressDetail
        case error
        case errorDetail
    }
}

public struct DockerProgressDetail: Codable, Equatable, Sendable {
    public let current: Int64?
    public let total: Int64?

    public init(current: Int64? = nil, total: Int64? = nil) {
        self.current = current
        self.total = total
    }
}

public struct DockerImageErrorDetail: Codable, Equatable, Sendable {
    public let message: String

    public init(message: String) {
        self.message = message
    }
}

public struct DockerImageLabelSelector: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let key: String
    public let value: String?

    public init(key: String, value: String? = nil) throws {
        guard !key.isEmpty, !key.contains("=") else {
            throw DockerImageAPIError.invalidReference(key)
        }
        self.key = key
        self.value = value
    }

    public init(from decoder: any Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        let components = rawValue.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        try self.init(key: String(components[0]), value: components.count == 2 ? String(components[1]) : nil)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    public var description: String {
        guard let value else { return key }
        return "\(key)=\(value)"
    }
}

private extension DockerImageMediaType {
    init(unchecked rawValue: String) {
        self.rawValue = rawValue
    }
}

private extension KeyedDecodingContainer {
    func decodeEmptyStringAsNil(forKey key: Key) throws -> DockerImageDigest? {
        guard let rawValue = try decodeIfPresent(String.self, forKey: key), !rawValue.isEmpty else {
            return nil
        }
        return try DockerImageDigest(rawValue)
    }
}
