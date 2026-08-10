import EngineModel
import Networking
import Testing

@Test
func networkManagerAllocatesAddressesDeterministicallyAndReusesDetachedAddress() async throws {
    let manager = NetworkManager()
    let firstExpectedAddress = try IPv4Address("10.24.0.2")
    let secondExpectedAddress = try IPv4Address("10.24.0.3")
    let network = try await manager.create(
        name: try NetworkName("development"),
        subnet: try IPv4Subnet(cidr: "10.24.0.0/29")
    )

    let first = try await manager.attach(containerID: ContainerID("web"), containerName: ContainerName("web"), to: network.id)
    let second = try await manager.attach(containerID: ContainerID("worker"), containerName: ContainerName("worker"), to: network.id)
    #expect(first.ipv4Address == firstExpectedAddress)
    #expect(second.ipv4Address == secondExpectedAddress)

    try await manager.detach(containerID: ContainerID("web"), from: network.id)
    let replacement = try await manager.attach(containerID: ContainerID("api"), containerName: ContainerName("api"), to: network.id)
    #expect(replacement.ipv4Address == first.ipv4Address)
}

@Test
func networkManagerChoosesTheFirstAvailableDefaultSubnetAndResolvesByNameOrIDPrefix() async throws {
    let manager = NetworkManager()
    let first = try await manager.create(name: NetworkName("first"))
    let second = try await manager.create(name: NetworkName("second"))

    #expect(first.subnet.description == "10.88.0.0/24")
    #expect(second.subnet.description == "10.88.1.0/24")
    #expect(try await manager.resolve("first") == first)
    #expect(try await manager.resolve(String(second.id.rawValue.prefix(8))) == second)
}

@Test
func networkManagerRejectsOverlappingSubnetsAndRemovalWithMembers() async throws {
    let manager = NetworkManager()
    let primary = try await manager.create(
        name: try NetworkName("primary"),
        subnet: try IPv4Subnet(cidr: "10.24.0.0/29")
    )

    await #expect(throws: NetworkManagerError.self) {
        _ = try await manager.create(
            name: try NetworkName("overlap"),
            subnet: try IPv4Subnet(cidr: "10.24.0.4/30")
        )
    }

    _ = try await manager.attach(containerID: ContainerID("web"), containerName: ContainerName("web"), to: primary.id)
    await #expect(throws: NetworkManagerError.self) {
        try await manager.remove(primary.id)
    }
}

@Test
func networkManagerAcceptsOnlyUnallocatedAddressesInItsSubnet() async throws {
    let manager = NetworkManager()
    let network = try await manager.create(
        name: try NetworkName("development"),
        subnet: try IPv4Subnet(cidr: "10.24.0.0/29")
    )
    let address = try IPv4Address("10.24.0.5")
    let attachment = try await manager.attach(
        containerID: ContainerID("database"),
        containerName: ContainerName("database"),
        requestedAddress: address,
        to: network.id
    )
    #expect(attachment.ipv4Address == address)

    await #expect(throws: NetworkAttachmentError.self) {
        _ = try await manager.attach(
            containerID: ContainerID("cache"),
            containerName: ContainerName("cache"),
            requestedAddress: address,
            to: network.id
        )
    }
}

@Test
func networkManagerHonorsAnIPRangeAndAuxiliaryReservations() async throws {
    let manager = NetworkManager()
    let reserved = try IPv4Address("10.25.0.3")
    let network = try await manager.create(
        name: NetworkName("scoped"),
        subnet: try IPv4Subnet(cidr: "10.25.0.0/24"),
        allocationSubnet: try IPv4Subnet(cidr: "10.25.0.128/25"),
        reservedAddresses: [reserved]
    )

    let automatic = try await manager.attach(
        containerID: ContainerID("web"),
        containerName: ContainerName("web"),
        to: network.id
    )
    let expectedAutomatic = try IPv4Address("10.25.0.130")
    #expect(automatic.ipv4Address == expectedAutomatic)

    let explicitOutsideRange = try IPv4Address("10.25.0.4")
    let explicit = try await manager.attach(
        containerID: ContainerID("explicit"),
        containerName: ContainerName("explicit"),
        requestedAddress: explicitOutsideRange,
        to: network.id
    )
    #expect(explicit.ipv4Address == explicitOutsideRange)

    await #expect(throws: NetworkAttachmentError.addressReserved(reserved)) {
        _ = try await manager.attach(
            containerID: ContainerID("reserved"),
            containerName: ContainerName("reserved"),
            requestedAddress: reserved,
            to: network.id
        )
    }
}
