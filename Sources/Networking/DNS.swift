public struct ServiceAddress: Sendable, Equatable {
    public let hostname: String
    public let address: String

    public init(hostname: String, address: String) {
        self.hostname = hostname
        self.address = address
    }
}
