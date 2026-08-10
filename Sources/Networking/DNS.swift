import EngineModel

/// A DNS answer on one logical Docker network. Both the name and address are
/// already validated model values; this type is deliberately not a pair of
/// unvalidated strings copied from request handlers.
public struct ServiceAddress: Sendable, Equatable {
    public let hostname: NetworkName
    public let address: IPv4Address

    public init(hostname: NetworkName, address: IPv4Address) {
        self.hostname = hostname
        self.address = address
    }
}

/// Builds the service-discovery view for a single Docker network. Docker
/// permits aliases to refer to multiple containers, so answers are stable
/// ordered lists rather than a lossy one-name/one-address dictionary.
public struct NetworkServiceResolver: Sendable, Equatable {
    private let addressesByHostname: [NetworkName: [IPv4Address]]

    public init(network: NetworkRecord) {
        var answers: [NetworkName: Set<IPv4Address>] = [:]
        for attachment in network.attachments.values {
            let containerName = try? NetworkName(attachment.containerName.rawValue)
            if let containerName {
                answers[containerName, default: []].insert(attachment.ipv4Address)
            }
            for alias in attachment.aliases {
                answers[alias, default: []].insert(attachment.ipv4Address)
            }
        }
        addressesByHostname = answers.mapValues { $0.sorted() }
    }

    public func resolve(_ hostname: NetworkName) -> [IPv4Address] {
        addressesByHostname[hostname] ?? []
    }

    public var serviceAddresses: [ServiceAddress] {
        addressesByHostname
            .flatMap { hostname, addresses in
                addresses.map { ServiceAddress(hostname: hostname, address: $0) }
            }
            .sorted {
                ($0.hostname.rawValue, $0.address.value) < ($1.hostname.rawValue, $1.address.value)
            }
    }
}
