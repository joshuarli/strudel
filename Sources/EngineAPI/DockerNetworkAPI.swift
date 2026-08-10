import Foundation

/// Docker's network-create payload. Wire strings are converted to the Engine
/// model's `NetworkName` and `IPv4Subnet` at the Engine boundary; they do not
/// become identifiers in state management code.
public struct DockerNetworkCreateRequest: Decodable, Sendable {
    public let name: String
    public let driver: String?
    public let ipam: DockerNetworkIPAMRequest?
    public let enableIPv4: Bool
    public let enableIPv6: Bool
    public let internalNetwork: Bool
    public let attachable: Bool
    public let ingress: Bool
    public let configOnly: Bool
    public let options: [String: String]
    public let labels: [String: String]

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case driver = "Driver"
        case ipam = "IPAM"
        case enableIPv4 = "EnableIPv4"
        case enableIPv6 = "EnableIPv6"
        case internalNetwork = "Internal"
        case attachable = "Attachable"
        case ingress = "Ingress"
        case configOnly = "ConfigOnly"
        case options = "Options"
        case labels = "Labels"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        driver = try values.decodeIfPresent(String.self, forKey: .driver)
        ipam = try values.decodeIfPresent(DockerNetworkIPAMRequest.self, forKey: .ipam)
        enableIPv4 = try values.decodeIfPresent(Bool.self, forKey: .enableIPv4) ?? true
        enableIPv6 = try values.decodeIfPresent(Bool.self, forKey: .enableIPv6) ?? false
        internalNetwork = try values.decodeIfPresent(Bool.self, forKey: .internalNetwork) ?? false
        attachable = try values.decodeIfPresent(Bool.self, forKey: .attachable) ?? false
        ingress = try values.decodeIfPresent(Bool.self, forKey: .ingress) ?? false
        configOnly = try values.decodeIfPresent(Bool.self, forKey: .configOnly) ?? false
        options = try values.decodeIfPresent([String: String].self, forKey: .options) ?? [:]
        labels = try values.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
    }
}

public struct DockerNetworkIPAMRequest: Decodable, Sendable {
    public let driver: String?
    public let configurations: [DockerNetworkIPAMConfigurationRequest]

    enum CodingKeys: String, CodingKey {
        case driver = "Driver"
        case configurations = "Config"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        driver = try values.decodeIfPresent(String.self, forKey: .driver)
        configurations = try values.decodeIfPresent([DockerNetworkIPAMConfigurationRequest].self, forKey: .configurations) ?? []
    }
}

public struct DockerNetworkIPAMConfigurationRequest: Decodable, Sendable {
    public let subnet: String?
    public let gateway: String?
    public let ipRange: String?
    public let auxiliaryAddresses: [String: String]

    enum CodingKeys: String, CodingKey {
        case subnet = "Subnet"
        case gateway = "Gateway"
        case ipRange = "IPRange"
        case auxiliaryAddresses = "AuxAddress"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        subnet = try values.decodeIfPresent(String.self, forKey: .subnet)
        gateway = try values.decodeIfPresent(String.self, forKey: .gateway)
        ipRange = try values.decodeIfPresent(String.self, forKey: .ipRange)
        auxiliaryAddresses = try values.decodeIfPresent([String: String].self, forKey: .auxiliaryAddresses) ?? [:]
    }
}

public struct DockerNetworkCreateResponse: Encodable, Sendable {
    public let id: String
    public let warning: String

    public init(id: String, warning: String = "") {
        self.id = id
        self.warning = warning
    }

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case warning = "Warning"
    }
}

public struct DockerNetworkSummary: Encodable, Sendable {
    public let name: String
    public let id: String
    public let created: String
    public let scope: String
    public let driver: String
    public let enableIPv4: Bool
    public let enableIPv6: Bool
    public let ipam: DockerNetworkIPAMResponse
    public let `internal`: Bool
    public let attachable: Bool
    public let ingress: Bool
    public let configFrom: DockerNetworkConfigFrom
    public let configOnly: Bool
    public let options: [String: String]
    public let labels: [String: String]

    public init(
        name: String,
        id: String,
        created: String,
        scope: String = "local",
        driver: String = "bridge",
        enableIPv4: Bool = true,
        enableIPv6: Bool = false,
        ipam: DockerNetworkIPAMResponse,
        internal: Bool = false,
        attachable: Bool = false,
        ingress: Bool = false,
        configFrom: DockerNetworkConfigFrom = DockerNetworkConfigFrom(),
        configOnly: Bool = false,
        options: [String: String] = [:],
        labels: [String: String] = [:]
    ) {
        self.name = name
        self.id = id
        self.created = created
        self.scope = scope
        self.driver = driver
        self.enableIPv4 = enableIPv4
        self.enableIPv6 = enableIPv6
        self.ipam = ipam
        self.internal = `internal`
        self.attachable = attachable
        self.ingress = ingress
        self.configFrom = configFrom
        self.configOnly = configOnly
        self.options = options
        self.labels = labels
    }

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case id = "Id"
        case created = "Created"
        case scope = "Scope"
        case driver = "Driver"
        case enableIPv4 = "EnableIPv4"
        case enableIPv6 = "EnableIPv6"
        case ipam = "IPAM"
        case `internal` = "Internal"
        case attachable = "Attachable"
        case ingress = "Ingress"
        case configFrom = "ConfigFrom"
        case configOnly = "ConfigOnly"
        case options = "Options"
        case labels = "Labels"
    }
}

public struct DockerNetworkInspection: Encodable, Sendable {
    public let summary: DockerNetworkSummary
    public let containers: [String: DockerNetworkContainer]

    public init(summary: DockerNetworkSummary, containers: [String: DockerNetworkContainer] = [:]) {
        self.summary = summary
        self.containers = containers
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(summary.name, forKey: .name)
        try container.encode(summary.id, forKey: .id)
        try container.encode(summary.created, forKey: .created)
        try container.encode(summary.scope, forKey: .scope)
        try container.encode(summary.driver, forKey: .driver)
        try container.encode(summary.enableIPv4, forKey: .enableIPv4)
        try container.encode(summary.enableIPv6, forKey: .enableIPv6)
        try container.encode(summary.ipam, forKey: .ipam)
        try container.encode(summary.internal, forKey: .internal)
        try container.encode(summary.attachable, forKey: .attachable)
        try container.encode(summary.ingress, forKey: .ingress)
        try container.encode(summary.configFrom, forKey: .configFrom)
        try container.encode(summary.configOnly, forKey: .configOnly)
        try container.encode(containers, forKey: .containers)
        try container.encode(summary.options, forKey: .options)
        try container.encode(summary.labels, forKey: .labels)
    }

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case id = "Id"
        case created = "Created"
        case scope = "Scope"
        case driver = "Driver"
        case enableIPv4 = "EnableIPv4"
        case enableIPv6 = "EnableIPv6"
        case ipam = "IPAM"
        case `internal` = "Internal"
        case attachable = "Attachable"
        case ingress = "Ingress"
        case configFrom = "ConfigFrom"
        case configOnly = "ConfigOnly"
        case containers = "Containers"
        case options = "Options"
        case labels = "Labels"
    }
}

public struct DockerNetworkIPAMResponse: Encodable, Sendable {
    public let driver: String
    public let configurations: [DockerNetworkIPAMConfigurationResponse]

    public init(driver: String = "default", configurations: [DockerNetworkIPAMConfigurationResponse]) {
        self.driver = driver
        self.configurations = configurations
    }

    enum CodingKeys: String, CodingKey {
        case driver = "Driver"
        case configurations = "Config"
    }
}

public struct DockerNetworkIPAMConfigurationResponse: Encodable, Sendable {
    public let subnet: String
    public let gateway: String
    public let ipRange: String?
    public let auxiliaryAddresses: [String: String]

    public init(
        subnet: String,
        gateway: String,
        ipRange: String? = nil,
        auxiliaryAddresses: [String: String] = [:]
    ) {
        self.subnet = subnet
        self.gateway = gateway
        self.ipRange = ipRange
        self.auxiliaryAddresses = auxiliaryAddresses
    }

    enum CodingKeys: String, CodingKey {
        case subnet = "Subnet"
        case gateway = "Gateway"
        case ipRange = "IPRange"
        case auxiliaryAddresses = "AuxiliaryAddresses"
    }
}

public struct DockerNetworkConfigFrom: Encodable, Sendable {
    public let network: String
    public init(network: String = "") { self.network = network }
    enum CodingKeys: String, CodingKey { case network = "Network" }
}

public struct DockerNetworkContainer: Encodable, Sendable {
    public let name: String
    public let endpointID: String
    public let macAddress: String
    public let ipv4Address: String
    public let ipv6Address: String

    public init(name: String, endpointID: String, macAddress: String = "", ipv4Address: String, ipv6Address: String = "") {
        self.name = name
        self.endpointID = endpointID
        self.macAddress = macAddress
        self.ipv4Address = ipv4Address
        self.ipv6Address = ipv6Address
    }

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case endpointID = "EndpointID"
        case macAddress = "MacAddress"
        case ipv4Address = "IPv4Address"
        case ipv6Address = "IPv6Address"
    }
}

public struct DockerNetworkConnectRequest: Decodable, Sendable {
    public let container: String
    public let endpoint: DockerNetworkEndpointConfig?

    enum CodingKeys: String, CodingKey {
        case container = "Container"
        case endpoint = "EndpointConfig"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        container = try values.decode(String.self, forKey: .container)
        endpoint = try values.decodeIfPresent(DockerNetworkEndpointConfig.self, forKey: .endpoint)
    }
}

public struct DockerNetworkEndpointConfig: Decodable, Sendable {
    public let aliases: [String]
    public let ipam: DockerNetworkEndpointIPAM?

    enum CodingKeys: String, CodingKey {
        case aliases = "Aliases"
        case ipam = "IPAMConfig"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        aliases = try values.decodeIfPresent([String].self, forKey: .aliases) ?? []
        ipam = try values.decodeIfPresent(DockerNetworkEndpointIPAM.self, forKey: .ipam)
    }
}

public struct DockerNetworkEndpointIPAM: Decodable, Sendable {
    public let ipv4Address: String?

    enum CodingKeys: String, CodingKey {
        case ipv4Address = "IPv4Address"
    }

    public init(from decoder: any Decoder) throws {
        ipv4Address = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .ipv4Address)
    }
}

public struct DockerNetworkDisconnectRequest: Decodable, Sendable {
    public let container: String
    public let force: Bool

    enum CodingKeys: String, CodingKey {
        case container = "Container"
        case force = "Force"
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        container = try values.decode(String.self, forKey: .container)
        force = try values.decodeIfPresent(Bool.self, forKey: .force) ?? false
    }
}
