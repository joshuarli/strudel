import EngineModel

public enum DockerBuildAPIError: Error, Equatable, Sendable {
    case missingTag
    case invalidTag(String)
    case contextArchiveRequiresBuildKit

    public var message: String {
        switch self {
        case .missingTag:
            "a build tag is required"
        case .invalidTag(let value):
            "invalid build tag: " + value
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

    public init(tag: ImageReference) {
        self.tag = tag
    }
}
