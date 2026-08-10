import EngineModel

/// The deterministic allocator for a single Docker network. Allocation order
/// is stable for the lifetime of the network record: the first free usable
/// address is chosen, while an explicit address must pass the same invariant.
public struct IPAddressPool: Sendable, Equatable {
    public let subnet: IPv4Subnet

    public init(subnet: IPv4Subnet) {
        self.subnet = subnet
    }

    public func nextAvailable(excluding allocated: Set<IPv4Address>) throws -> IPv4Address {
        var candidate = subnet.firstAssignableAddress.value
        while candidate <= subnet.lastAssignableAddress.value {
            let address = IPv4Address(value: candidate)
            if !allocated.contains(address) {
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
