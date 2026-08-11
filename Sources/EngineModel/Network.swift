import Foundation

public struct NetworkID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// Canonical Docker network name. It is intentionally distinct from a
/// container name: networks are a separate namespace and their validation is
/// enforced at the model boundary, not in route handlers.
public struct NetworkName: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty,
              rawValue.unicodeScalars.allSatisfy(Self.isPermitted) else {
            throw NetworkNameError.invalid
        }
        self.rawValue = rawValue
    }

    public var description: String { rawValue }

    private static func isPermitted(_ scalar: Unicode.Scalar) -> Bool {
        ("A"..."Z").contains(Character(scalar)) ||
            ("a"..."z").contains(Character(scalar)) ||
            ("0"..."9").contains(Character(scalar)) ||
            scalar == "_" || scalar == "." || scalar == "-"
    }
}

public enum NetworkNameError: Error, Equatable, Sendable {
    case invalid
}

/// A four-octet IPv4 address whose textual rendering is derived from its
/// numeric representation. This prevents subnet comparisons from depending on
/// spelling differences such as leading zeroes.
public struct IPv4Address: Hashable, Codable, Sendable, CustomStringConvertible, Comparable {
    public let value: UInt32

    public init(_ text: String) throws {
        let octets = text.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4,
              let a = UInt8(octets[0]), let b = UInt8(octets[1]),
              let c = UInt8(octets[2]), let d = UInt8(octets[3]) else {
            throw IPv4AddressError.invalid
        }
        value = (UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d)
    }

    public init(value: UInt32) { self.value = value }

    public var description: String {
        "\((value >> 24) & 0xff).\((value >> 16) & 0xff).\((value >> 8) & 0xff).\(value & 0xff)"
    }

    public static func < (lhs: IPv4Address, rhs: IPv4Address) -> Bool { lhs.value < rhs.value }
}

public enum IPv4AddressError: Error, Equatable, Sendable { case invalid }

public struct IPv4Subnet: Hashable, Codable, Sendable, CustomStringConvertible {
    public let network: IPv4Address
    public let prefixLength: UInt8

    public init(cidr: String) throws {
        let components = cidr.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2,
              let prefix = UInt8(components[1]), prefix <= 30 else {
            throw IPv4SubnetError.invalid
        }
        let address = try IPv4Address(String(components[0]))
        let mask = UInt32.max << (32 - UInt32(prefix))
        guard address.value & ~mask == 0 else { throw IPv4SubnetError.hostBitsSet }
        network = address
        prefixLength = prefix
    }

    public init(network: IPv4Address, prefixLength: UInt8) throws {
        try self.init(cidr: "\(network)/\(prefixLength)")
    }

    public var description: String { "\(network)/\(prefixLength)" }
    public var gateway: IPv4Address { IPv4Address(value: network.value + 1) }
    public var broadcast: IPv4Address {
        let mask = UInt32.max << (32 - UInt32(prefixLength))
        return IPv4Address(value: network.value | ~mask)
    }

    /// Docker-style bridge networks reserve the subnet address, broadcast
    /// address, and gateway. This range is deliberately expressed as numeric
    /// addresses so allocation never relies on lexicographic string ordering.
    public var firstAssignableAddress: IPv4Address { IPv4Address(value: network.value + 2) }
    public var lastAssignableAddress: IPv4Address { IPv4Address(value: broadcast.value - 1) }

    public func contains(_ address: IPv4Address) -> Bool {
        let mask = UInt32.max << (32 - UInt32(prefixLength))
        return address.value & mask == network.value
    }
}

public enum IPv4SubnetError: Error, Equatable, Sendable {
    case invalid
    case hostBitsSet
}

public struct NetworkAttachment: Codable, Equatable, Sendable {
    public let containerID: ContainerID
    /// The canonical Engine container name is carried with the membership so
    /// `/networks/{id}` inspection and service discovery agree on identity.
    public let containerName: ContainerName
    public let aliases: [NetworkName]
    public let ipv4Address: IPv4Address

    public init(
        containerID: ContainerID,
        containerName: ContainerName,
        aliases: [NetworkName],
        ipv4Address: IPv4Address
    ) {
        self.containerID = containerID
        self.containerName = containerName
        self.aliases = aliases
        self.ipv4Address = ipv4Address
    }
}

/// Docker labels are intentionally client-defined metadata. Their keys and
/// values cannot be constrained to an Engine-owned vocabulary, so they are
/// contained in this explicit value type rather than spread as dictionaries
/// through network lifecycle APIs.
public struct NetworkLabels: Codable, Equatable, Sendable {
    public let values: [String: String]

    public init(_ values: [String: String] = [:]) {
        self.values = values
    }
}

public struct NetworkRecord: Codable, Equatable, Sendable {
    public let id: NetworkID
    public let name: NetworkName
    public let subnet: IPv4Subnet
    public let allocationSubnet: IPv4Subnet?
    public let reservedAddresses: Set<IPv4Address>
    public let auxiliaryAddresses: [String: IPv4Address]
    public let labels: NetworkLabels
    public let createdAt: Date
    public private(set) var attachments: [ContainerID: NetworkAttachment]

    public init(
        id: NetworkID,
        name: NetworkName,
        subnet: IPv4Subnet,
        allocationSubnet: IPv4Subnet? = nil,
        reservedAddresses: Set<IPv4Address> = [],
        auxiliaryAddresses: [String: IPv4Address] = [:],
        labels: NetworkLabels = NetworkLabels(),
        createdAt: Date = Date(),
        attachments: [ContainerID: NetworkAttachment] = [:]
    ) throws {
        self.id = id
        self.name = name
        self.subnet = subnet
        if let allocationSubnet {
            guard subnet.contains(allocationSubnet.network),
                  subnet.contains(allocationSubnet.broadcast) else {
                throw NetworkRecordError.allocationRangeOutsideSubnet
            }
        }
        let allReservedAddresses = reservedAddresses.union(auxiliaryAddresses.values)
        guard allReservedAddresses.allSatisfy({
            $0 >= subnet.firstAssignableAddress && $0 <= subnet.lastAssignableAddress
        }) else {
            throw NetworkRecordError.reservedAddressOutsideSubnet
        }
        self.allocationSubnet = allocationSubnet
        self.reservedAddresses = allReservedAddresses
        self.auxiliaryAddresses = auxiliaryAddresses
        self.labels = labels
        self.createdAt = createdAt
        self.attachments = [:]
        for attachment in attachments.values {
            try attach(attachment)
        }
    }

    public mutating func attach(_ attachment: NetworkAttachment) throws {
        guard attachments[attachment.containerID] == nil else {
            throw NetworkAttachmentError.alreadyAttached(attachment.containerID)
        }
        guard Set(attachment.aliases).count == attachment.aliases.count else {
            throw NetworkAttachmentError.duplicateAlias
        }
        guard attachment.ipv4Address >= subnet.firstAssignableAddress,
              attachment.ipv4Address <= subnet.lastAssignableAddress else {
            throw NetworkAttachmentError.addressOutsideSubnet(attachment.ipv4Address)
        }
        guard !reservedAddresses.contains(attachment.ipv4Address) else {
            throw NetworkAttachmentError.addressReserved(attachment.ipv4Address)
        }
        guard !attachments.values.contains(where: { $0.ipv4Address == attachment.ipv4Address }) else {
            throw NetworkAttachmentError.addressInUse(attachment.ipv4Address)
        }
        attachments[attachment.containerID] = attachment
    }

    public mutating func detach(_ containerID: ContainerID) throws {
        guard attachments.removeValue(forKey: containerID) != nil else {
            throw NetworkAttachmentError.notAttached(containerID)
        }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case subnet
        case allocationSubnet
        case reservedAddresses
        case auxiliaryAddresses
        case labels
        case createdAt
        case attachments
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: values.decode(NetworkID.self, forKey: .id),
            name: values.decode(NetworkName.self, forKey: .name),
            subnet: values.decode(IPv4Subnet.self, forKey: .subnet),
            allocationSubnet: try values.decodeIfPresent(IPv4Subnet.self, forKey: .allocationSubnet),
            reservedAddresses: try values.decodeIfPresent(Set<IPv4Address>.self, forKey: .reservedAddresses) ?? [],
            auxiliaryAddresses: try values.decodeIfPresent([String: IPv4Address].self, forKey: .auxiliaryAddresses) ?? [:],
            labels: try values.decodeIfPresent(NetworkLabels.self, forKey: .labels) ?? NetworkLabels(),
            createdAt: try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast,
            attachments: try values.decodeIfPresent([ContainerID: NetworkAttachment].self, forKey: .attachments) ?? [:]
        )
    }
}

public enum NetworkAttachmentError: Error, Equatable, Sendable {
    case alreadyAttached(ContainerID)
    case notAttached(ContainerID)
    case duplicateAlias
    case addressOutsideSubnet(IPv4Address)
    case addressInUse(IPv4Address)
    case addressReserved(IPv4Address)
}

public enum NetworkRecordError: Error, Equatable, Sendable {
    case allocationRangeOutsideSubnet
    case reservedAddressOutsideSubnet
}
