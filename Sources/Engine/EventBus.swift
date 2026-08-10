import EngineModel
import Foundation

/// A small in-process event fan-out used by Docker's streaming `/events`
/// endpoint. The daemon is single-process, so an actor is the durable
/// concurrency boundary; event delivery itself never performs socket I/O.
public actor EngineEventBus {
    private var subscribers: [UUID: AsyncStream<EngineEvent>.Continuation] = [:]

    public init() {}

    public func subscribe() -> AsyncStream<EngineEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            subscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.remove(id) }
            }
        }
    }

    public func publish(_ event: EngineEvent) {
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }

    private func remove(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }
}
