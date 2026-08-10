import EngineModel
import Foundation

/// Authoritative Engine-side network state. Native VM interfaces are a
/// separate runtime concern: this actor owns Docker identities, membership,
/// aliases, and deterministic IPv4 allocations regardless of how the runtime
/// materializes an interface.
public actor NetworkManager {
    private var networks: [NetworkID: NetworkRecord] = [:]
    private var identifiersByName: [NetworkName: NetworkID] = [:]

    public init() {}

    /// The built-in Docker bridge is a logical Engine record. Its runtime
    /// interface is supplied independently by the entitlement-free NAT data
    /// plane, so creating this record never touches host networking state.
    public func ensureDefaultNetwork() throws -> NetworkRecord {
        let defaultName = try! NetworkName("bridge")
        if let existing = network(named: defaultName) {
            return existing
        }
        return try create(
            name: defaultName,
            labels: NetworkLabels(["com.docker.network.default": "true"])
        )
    }

    public func network(for id: NetworkID) -> NetworkRecord? {
        networks[id]
    }

    public func network(named name: NetworkName) -> NetworkRecord? {
        identifiersByName[name].flatMap { networks[$0] }
    }

    public func allNetworks() -> [NetworkRecord] {
        networks.values.sorted { $0.name.rawValue < $1.name.rawValue }
    }

    @discardableResult
    public func create(
        name: NetworkName,
        subnet: IPv4Subnet? = nil,
        allocationSubnet: IPv4Subnet? = nil,
        reservedAddresses: Set<IPv4Address> = [],
        auxiliaryAddresses: [String: IPv4Address] = [:],
        labels: NetworkLabels = NetworkLabels()
    ) throws -> NetworkRecord {
        let selectedSubnet = try subnet ?? nextDefaultSubnet()
        let network = try NetworkRecord(
            id: NetworkID(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()),
            name: name,
            subnet: selectedSubnet,
            allocationSubnet: allocationSubnet,
            reservedAddresses: reservedAddresses,
            auxiliaryAddresses: auxiliaryAddresses,
            labels: labels
        )
        try insert(network)
        return network
    }

    public func insert(_ network: NetworkRecord) throws {
        guard networks[network.id] == nil else {
            throw NetworkManagerError.identifierInUse(network.id)
        }
        guard identifiersByName[network.name] == nil else {
            throw NetworkManagerError.nameInUse(network.name)
        }
        guard !networks.values.contains(where: { Self.overlaps($0.subnet, network.subnet) }) else {
            throw NetworkManagerError.subnetOverlaps(network.subnet)
        }
        networks[network.id] = network
        identifiersByName[network.name] = network.id
    }

    public func restore(_ network: NetworkRecord) throws {
        try insert(network)
    }

    @discardableResult
    public func attach(
        containerID: ContainerID,
        containerName: ContainerName,
        aliases: [NetworkName] = [],
        requestedAddress: IPv4Address? = nil,
        to networkID: NetworkID
    ) throws -> NetworkAttachment {
        guard var network = networks[networkID] else {
            throw NetworkManagerError.notFound(networkID)
        }
        let allocated = Set(network.attachments.values.map(\.ipv4Address))
        let address = try requestedAddress ?? IPAddressPool(
            subnet: network.subnet,
            allocationSubnet: network.allocationSubnet,
            reservedAddresses: network.reservedAddresses
        ).nextAvailable(excluding: allocated)
        let attachment = NetworkAttachment(
            containerID: containerID,
            containerName: containerName,
            aliases: aliases,
            ipv4Address: address
        )
        try network.attach(attachment)
        networks[networkID] = network
        return attachment
    }

    public func detach(containerID: ContainerID, from networkID: NetworkID) throws {
        guard var network = networks[networkID] else {
            throw NetworkManagerError.notFound(networkID)
        }
        try network.detach(containerID)
        networks[networkID] = network
    }

    public func remove(_ networkID: NetworkID) throws {
        guard let network = networks[networkID] else {
            throw NetworkManagerError.notFound(networkID)
        }
        guard network.attachments.isEmpty else {
            throw NetworkManagerError.hasAttachments(networkID)
        }
        networks.removeValue(forKey: networkID)
        identifiersByName.removeValue(forKey: network.name)
    }

    /// Docker accepts either a network name or an unambiguous ID prefix at
    /// every network endpoint. Exact names win over prefixes, mirroring its
    /// resource selector behavior without conflating the two identifier types.
    public func resolve(_ identifier: String) throws -> NetworkRecord {
        if let network = networks[NetworkID(identifier)] {
            return network
        }
        if let name = try? NetworkName(identifier), let id = identifiersByName[name], let network = networks[id] {
            return network
        }
        let matches = networks.values.filter { $0.id.rawValue.hasPrefix(identifier) }
        switch matches.count {
        case 1: return matches[0]
        case 0: throw NetworkManagerError.notFound(NetworkID(identifier))
        default: throw NetworkManagerError.ambiguousIDPrefix(identifier)
        }
    }

    private func nextDefaultSubnet() throws -> IPv4Subnet {
        // The default pool is private Engine address space, not a claim about
        // host routing. A future runtime data plane—vmnet or entitlement-free—
        // must validate its configured subnet against this record before a VM
        // interface is created.
        for thirdOctet in UInt32(0)...UInt32(255) {
            let address = IPv4Address(value: (10 << 24) | (88 << 16) | (thirdOctet << 8))
            let candidate = try IPv4Subnet(network: address, prefixLength: 24)
            if !networks.values.contains(where: { Self.overlaps($0.subnet, candidate) }) {
                return candidate
            }
        }
        throw NetworkManagerError.defaultAddressPoolExhausted
    }

    private static func overlaps(_ lhs: IPv4Subnet, _ rhs: IPv4Subnet) -> Bool {
        lhs.contains(rhs.network) || rhs.contains(lhs.network)
    }
}

public enum NetworkManagerError: Error, Equatable, Sendable {
    case notFound(NetworkID)
    case identifierInUse(NetworkID)
    case nameInUse(NetworkName)
    case subnetOverlaps(IPv4Subnet)
    case hasAttachments(NetworkID)
    case ambiguousIDPrefix(String)
    case defaultAddressPoolExhausted
}
