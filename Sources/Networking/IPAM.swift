import EngineModel

/// The deterministic allocator for a single Docker network. Allocation order
/// is stable for the lifetime of the network record: the first free usable
/// address is chosen, while an explicit address must pass the same invariant.
public struct IPAddressPool: Sendable, Equatable {
    public let subnet: IPv4Subnet
    public let allocationSubnet: IPv4Subnet?
    public let reservedAddresses: Set<IPv4Address>

    public init(
        subnet: IPv4Subnet,
        allocationSubnet: IPv4Subnet? = nil,
        reservedAddresses: Set<IPv4Address> = []
    ) {
        self.subnet = subnet
        self.allocationSubnet = allocationSubnet
        self.reservedAddresses = reservedAddresses
    }

    public func nextAvailable(excluding allocated: Set<IPv4Address>) throws -> IPv4Address {
        let pool = allocationSubnet ?? subnet
        var candidate = pool.firstAssignableAddress.value
        while candidate <= pool.lastAssignableAddress.value {
            let address = IPv4Address(value: candidate)
            if !allocated.contains(address) && !reservedAddresses.contains(address) {
                return address
            }
            candidate += 1
        }
        throw IPAddressPoolError.exhausted(subnet)
    }
}

public enum IPAddressPoolError: Error, Equatable, Sendable {
    case exhausted(IPv4Subnet)
}
