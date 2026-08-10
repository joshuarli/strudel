import EngineModel
import Foundation

public enum BuildKitVMState: Codable, Equatable, Sendable {
    case stopped
    case starting
    case running(BuildKitRemoteEndpoint)
    case stopping
    case failed(BuildKitVMFailure)
}

public enum BuildKitVMFailure: Codable, Equatable, Sendable {
    case runtimeUnavailable(BuildKitRuntimeUnavailableReason)
    case transportUnavailable(BuildKitTransportUnavailableReason)
    case runtimeFailure
    case transportFailure
}

public enum BuildKitLifecycleOperation: String, Codable, Equatable, Sendable {
    case start
    case stop
    case connect
    case build
    case cacheDiskUsage
    case cachePrune
}

/// The VM state machine is kept separate from the runtime adapter. This makes
/// invalid lifecycle transitions observable in tests and prevents an adapter
/// from silently changing the Engine's durable view of the BuildKit guest.
public struct BuildKitVM: Codable, Equatable, Sendable {
    public let configuration: BuildKitConfiguration
    public private(set) var state: BuildKitVMState

    public init(
        configuration: BuildKitConfiguration,
        state: BuildKitVMState = .stopped
    ) throws {
        self.configuration = configuration
        self.state = state
        try Self.validateInitialState(state, configuration: configuration)
    }

    public var identifier: BuildKitVMIdentifier { configuration.identifier }

    public mutating func transition(to nextState: BuildKitVMState) throws {
        guard Self.isAllowedTransition(from: state, to: nextState) else {
            throw BuildKitStateTransitionError.invalidTransition(from: state, to: nextState)
        }
        state = nextState
    }

    private static func validateInitialState(
        _ state: BuildKitVMState,
        configuration: BuildKitConfiguration
    ) throws {
        if case .running(let endpoint) = state, endpoint != configuration.publicEndpoint {
            throw BuildKitStateTransitionError.runningEndpointDoesNotMatchConfiguration
        }
    }

    private static func isAllowedTransition(
        from current: BuildKitVMState,
        to next: BuildKitVMState
    ) -> Bool {
        switch (current, next) {
        case (.stopped, .starting),
             (.starting, .running),
             (.starting, .failed),
             (.running, .stopping),
             (.running, .failed),
             (.stopping, .stopped),
             (.stopping, .failed),
             (.failed, .stopping),
             (.failed, .starting),
             (.failed, .stopped):
            return true
        default:
            return false
        }
    }
}

public enum BuildKitStateTransitionError: Error, Equatable, Sendable {
    case invalidTransition(from: BuildKitVMState, to: BuildKitVMState)
    case runningEndpointDoesNotMatchConfiguration
}

public enum BuildKitRuntimeUnavailableReason: String, Codable, Equatable, Sendable {
    /// The repository intentionally has no signed Linux BuildKit guest image
    /// or Apple VM runtime adapter on hosts where that artifact is unavailable.
    case linuxBuildKitGuestNotProvisioned
    case hostRuntimeUnavailable
}

public enum BuildKitTransportUnavailableReason: String, Codable, Equatable, Sendable {
    case forwardingBridgeNotProvisioned
    case guestEndpointUnavailable
}

public enum BuildKitBuildUnavailableReason: String, Codable, Equatable, Sendable {
    /// Retained for hosts that deliberately construct the unavailable test
    /// adapter instead of the Containerization-backed guest runtime.
    case engineBuildIntegrationPending
}

public enum BuildKitCacheOperation: String, Codable, Equatable, Sendable {
    case diskUsage
    case prune
}

public enum BuildKitError: Error, Equatable, Sendable {
    case invalidOperation(BuildKitLifecycleOperation, state: BuildKitVMState)
    case runtimeUnavailable(BuildKitLifecycleOperation, reason: BuildKitRuntimeUnavailableReason)
    case transportUnavailable(BuildKitTransportUnavailableReason)
    case runtimeReturnedUnexpectedGuest(expected: BuildKitVMIdentifier, actual: BuildKitVMIdentifier)
    case bridgeReturnedUnexpectedEndpoints
    case buildResultReferenceMismatch(expected: ImageReference, actual: ImageReference)
    case buildUnavailable(BuildKitBuildUnavailableReason)
    case cacheUnavailable(BuildKitCacheOperation)
}
