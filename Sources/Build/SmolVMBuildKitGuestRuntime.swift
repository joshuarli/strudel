import EngineModel
import Foundation

/// The native boundary that a BuildKit guest implementation must provide.
/// The production provider is backed by `SmolVMSDK`; this protocol keeps the
/// lifecycle state machine independently testable without a VM.
public protocol SmolVMBuildKitGuestProvider: Sendable {
    func start(configuration: BuildKitConfiguration) async throws -> BuildKitGuest
    func stop(_ guest: BuildKitGuest) async throws
    func build(
        _ request: BuildKitBuildRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitBuildResult
    func discard(_ result: BuildKitBuildResult) async throws
    func diskUsage(configuration: BuildKitConfiguration) async throws -> [BuildKitCacheRecord]
    func prune(
        _ request: BuildKitCachePruneRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitCachePruneResult
}

/// BuildKit guest adapter for smolvm's native embedded runtime.
///
/// This is deliberately a hard cutover. There is no legacy VM-framework
/// implementation and no `smolvm` executable fallback in this target. The
/// default provider remains explicit-unavailable for isolated tests; the
/// daemon injects the native SDK provider and never falls back to a CLI.
public actor SmolVMBuildKitGuestRuntime: BuildKitGuestRuntime {
    private let provider: any SmolVMBuildKitGuestProvider
    private var guest: BuildKitGuest?

    public init(
        provider: any SmolVMBuildKitGuestProvider = UnavailableSmolVMBuildKitGuestProvider()
    ) {
        self.provider = provider
    }

    public func start(configuration: BuildKitConfiguration) async throws -> BuildKitGuest {
        guard guest == nil else {
            throw BuildKitGuestRuntimeError.alreadyRunning(configuration.identifier)
        }

        let startedGuest = try await provider.start(configuration: configuration)
        guard startedGuest.identifier == configuration.identifier else {
            try? await provider.stop(startedGuest)
            throw BuildKitGuestRuntimeError.unexpectedGuest(startedGuest.identifier)
        }
        guest = startedGuest
        return startedGuest
    }

    public func stop(_ guest: BuildKitGuest) async throws {
        guard let activeGuest = self.guest else {
            throw BuildKitGuestRuntimeError.notRunning(guest.identifier)
        }
        guard guest.identifier == activeGuest.identifier else {
            throw BuildKitGuestRuntimeError.unexpectedGuest(guest.identifier)
        }

        try await provider.stop(activeGuest)
        self.guest = nil
    }

    public func build(
        _ request: BuildKitBuildRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitBuildResult {
        try requireRunning(configuration.identifier)
        return try await provider.build(request, configuration: configuration)
    }

    public func discard(_ result: BuildKitBuildResult) async throws {
        try await provider.discard(result)
    }

    public func diskUsage(
        configuration: BuildKitConfiguration
    ) async throws -> [BuildKitCacheRecord] {
        try requireRunning(configuration.identifier)
        return try await provider.diskUsage(configuration: configuration)
    }

    public func prune(
        _ request: BuildKitCachePruneRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitCachePruneResult {
        try requireRunning(configuration.identifier)
        return try await provider.prune(request, configuration: configuration)
    }

    private func requireRunning(_ identifier: BuildKitVMIdentifier) throws {
        guard let guest, guest.identifier == identifier else {
            throw BuildKitGuestRuntimeError.notRunning(identifier)
        }
    }
}

/// The exact boundary used by deliberately isolated tests or hosts that omit
/// the native SDK asset bundle. Production must inject
/// `SmolVMNativeBuildKitGuestProvider` rather than substituting another VMM or
/// a `smolvm` executable fallback.
public struct UnavailableSmolVMBuildKitGuestProvider: SmolVMBuildKitGuestProvider, Sendable {
    public static let nativeSDKRequirement =
        "smolvm must expose EmbeddedRuntime through a Swift module or stable C ABI"

    public init() {}

    public func start(configuration: BuildKitConfiguration) async throws -> BuildKitGuest {
        _ = configuration
        throw unavailable()
    }

    public func stop(_ guest: BuildKitGuest) async throws {
        _ = guest
        throw unavailable()
    }

    public func build(
        _ request: BuildKitBuildRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitBuildResult {
        _ = request
        _ = configuration
        throw unavailable()
    }

    public func discard(_ result: BuildKitBuildResult) async throws {
        _ = result
        throw unavailable()
    }

    public func diskUsage(
        configuration: BuildKitConfiguration
    ) async throws -> [BuildKitCacheRecord] {
        _ = configuration
        throw unavailable()
    }

    public func prune(
        _ request: BuildKitCachePruneRequest,
        configuration: BuildKitConfiguration
    ) async throws -> BuildKitCachePruneResult {
        _ = request
        _ = configuration
        throw unavailable()
    }

    private func unavailable() -> BuildKitGuestRuntimeError {
        .nativeSDKUnavailable(Self.nativeSDKRequirement)
    }
}

/// Failures at the guest-provider boundary. The old framework-specific container
/// and filesystem errors intentionally do not exist after the hard cutover.
public enum BuildKitGuestRuntimeError: Error, Equatable, Sendable {
    case nativeSDKUnavailable(String)
    case alreadyRunning(BuildKitVMIdentifier)
    case notRunning(BuildKitVMIdentifier)
    case unexpectedGuest(BuildKitVMIdentifier)
}
