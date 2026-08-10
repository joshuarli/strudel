import Build
import EngineModel
import Foundation

public enum DockerBuildAPIError: Error, Equatable, Sendable {
    case missingTag
    case invalidTag(String)
    case invalidDockerfile(String)
    case invalidBuildArguments
    case invalidCacheReference
    case invalidBuildPruneRequest
    case contextArchiveRequiresBuildKit

    public var message: String {
        switch self {
        case .missingTag:
            "a build tag is required"
        case .invalidTag(let value):
            "invalid build tag: " + value
        case .invalidDockerfile(let value):
            "invalid Dockerfile path: " + value
        case .invalidBuildArguments:
            "invalid build arguments"
        case .invalidCacheReference:
            "invalid BuildKit cache reference"
        case .invalidBuildPruneRequest:
            "invalid build cache prune request"
        case .contextArchiveRequiresBuildKit:
            "Dockerfile builds require a running BuildKit backend"
        }
    }
}

/// Query values for `POST /build`. The request body is an Engine tar stream;
/// it is deliberately not buffered into this DTO. BuildKit owns Dockerfile
/// and context interpretation once the guest adapter is available.
public struct DockerBuildRequest: Sendable, Equatable {
    public let tag: ImageReference
    public let dockerfile: BuildKitDockerfilePath
    public let buildArguments: [String: String]
    public let target: String?
    public let noCache: Bool
    public let cacheFrom: [String]
    public let cacheTo: [String]

    public init(
        tag: ImageReference,
        dockerfile: BuildKitDockerfilePath = .default,
        buildArguments: [String: String] = [:],
        target: String? = nil,
        noCache: Bool = false,
        cacheFrom: [String] = [],
        cacheTo: [String] = []
    ) {
        self.tag = tag.canonicalDockerReference()
        self.dockerfile = dockerfile
        self.buildArguments = buildArguments
        self.target = target
        self.noCache = noCache
        self.cacheFrom = cacheFrom
        self.cacheTo = cacheTo
    }

    public func validateForCurrentRuntime() throws {
        guard buildArguments.keys.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
            throw DockerBuildAPIError.invalidBuildArguments
        }
        guard cacheFrom.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }),
              cacheTo.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
            throw DockerBuildAPIError.invalidCacheReference
        }
        if let target {
            guard !target.isEmpty, !target.contains("\0") else {
                throw DockerBuildAPIError.invalidBuildArguments
            }
        }
    }
}

public struct DockerBuildPruneResponse: Encodable, Sendable, Equatable {
    public let cachesDeleted: [String]?
    public let spaceReclaimed: Int64

    public init(cachesDeleted: [String]?, spaceReclaimed: Int64) {
        self.cachesDeleted = cachesDeleted
        self.spaceReclaimed = spaceReclaimed
    }

    enum CodingKeys: String, CodingKey {
        case cachesDeleted = "CachesDeleted"
        case spaceReclaimed = "SpaceReclaimed"
    }
}

public struct DockerBuildProgress: Encodable, Sendable, Equatable {
    public let stream: String

    public init(stream: String) {
        self.stream = stream
    }
}
