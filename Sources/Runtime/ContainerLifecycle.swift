import EngineModel

public actor ContainerLifecycle {
    private var states: [ContainerID: ContainerLifecycleState] = [:]

    public init() {}

    public func state(for containerID: ContainerID) -> ContainerLifecycleState? {
        states[containerID]
    }

    public func setState(_ state: ContainerLifecycleState, for containerID: ContainerID) {
        states[containerID] = state
    }
}
