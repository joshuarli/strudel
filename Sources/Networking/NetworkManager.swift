import EngineModel

public actor NetworkManager {
    private var networks: [NetworkID: NetworkRecord] = [:]

    public init() {}

    public func network(for id: NetworkID) -> NetworkRecord? {
        networks[id]
    }

    public func insert(_ network: NetworkRecord) {
        networks[network.id] = network
    }
}
