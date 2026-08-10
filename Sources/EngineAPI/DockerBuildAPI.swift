import Build
import EngineModel
import Foundation

public enum DockerBuildAPIError: Error, Equatable, Sendable {
    case missingTag
    case invalidTag(String)
    case invalidDockerfile(String)
    case invalidBuildArguments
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

    public init(
        tag: ImageReference,
        dockerfile: BuildKitDockerfilePath = .default,
        buildArguments: [String: String] = [:],
        target: String? = nil,
        noCache: Bool = false
    ) {
        self.tag = tag.canonicalDockerReference()
        self.dockerfile = dockerfile
        self.buildArguments = buildArguments
        self.target = target
        self.noCache = noCache
    }

    public func validateForCurrentRuntime() throws {
        guard buildArguments.keys.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
            throw DockerBuildAPIError.invalidBuildArguments
        }
        if let target {
            guard !target.isEmpty, !target.contains("\0") else {
                throw DockerBuildAPIError.invalidBuildArguments
            }
        }
    }
}

public struct DockerBuildProgress: Encodable, Sendable, Equatable {
    public let stream: String

    public init(stream: String) {
        self.stream = stream
    }
}
