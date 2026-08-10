import EngineModel
import Foundation
import Testing

@Test
func networkRecordReservesSubnetGatewayAndBroadcastAddresses() throws {
    let assignedAddress = try IPv4Address("10.24.0.2")
    var network = try NetworkRecord(
        id: NetworkID("network-1"),
        name: try NetworkName("development"),
        subnet: try IPv4Subnet(cidr: "10.24.0.0/29")
    )

    try network.attach(
        NetworkAttachment(
            containerID: ContainerID("web"),
            containerName: try ContainerName("web"),
            aliases: [try NetworkName("frontend")],
            ipv4Address: assignedAddress
        )
    )

    #expect(network.attachments[ContainerID("web")]?.ipv4Address == assignedAddress)
    #expect(throws: NetworkAttachmentError.self) {
        try network.attach(
            NetworkAttachment(
                containerID: ContainerID("gateway"),
                containerName: try ContainerName("gateway"),
                aliases: [],
                ipv4Address: try IPv4Address("10.24.0.1")
            )
        )
    }
    #expect(throws: NetworkAttachmentError.self) {
        try network.attach(
            NetworkAttachment(
                containerID: ContainerID("broadcast"),
                containerName: try ContainerName("broadcast"),
                aliases: [],
                ipv4Address: try IPv4Address("10.24.0.7")
            )
        )
    }
}

@Test
func networkRecordRejectsDuplicateAliasesWithinOneAttachment() throws {
    var network = try NetworkRecord(
        id: NetworkID("network-1"),
        name: try NetworkName("development"),
        subnet: try IPv4Subnet(cidr: "10.24.0.0/29")
    )
    let alias = try NetworkName("web")

    #expect(throws: NetworkAttachmentError.duplicateAlias) {
        try network.attach(
            NetworkAttachment(
                containerID: ContainerID("web"),
                containerName: try ContainerName("web"),
                aliases: [alias, alias],
                ipv4Address: try IPv4Address("10.24.0.2")
            )
        )
    }
}

@Test
func networkRecordRejectsInvalidPersistedAttachments() throws {
    let invalidPersistedRecord = Data(
        """
        {
          "id": {"rawValue": "network-1"},
          "name": {"rawValue": "development"},
          "subnet": {"network": {"value": 169345024}, "prefixLength": 29},
          "attachments": [
            {"rawValue": "web"},
            {
              "containerID": {"rawValue": "web"},
              "containerName": {"rawValue": "web"},
              "aliases": [],
              "ipv4Address": {"value": 169345025}
            }
          ]
        }
        """.utf8
    )
    #expect(throws: NetworkAttachmentError.self) {
        _ = try JSONDecoder().decode(NetworkRecord.self, from: invalidPersistedRecord)
    }
}

@Test(arguments: ["10.24.0.1/29", "10.24.0.0/31", "not-a-cidr"])
func ipv4SubnetRejectsAddressesThatCannotDefineContainerAddressSpace(cidr: String) {
    #expect(throws: IPv4SubnetError.self) {
        _ = try IPv4Subnet(cidr: cidr)
    }
}
