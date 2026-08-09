public struct IPAddressPool: Sendable, Equatable {
    public let cidr: String

    public init(cidr: String) {
        self.cidr = cidr
    }
}
