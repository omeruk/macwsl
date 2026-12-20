/// A distribution that a stop without `--force` found busy, with the reason: the guest's answer,
/// or why the guest could not say (docs/decisions/0031-stopping-a-busy-guest.md, decision 10).
public struct BusyDistribution: Codable, Equatable, Sendable {
    public let name: String
    /// A clause without a final period, such as `unattended-upgrade is running`.
    public let reason: String

    public init(name: String, reason: String) {
        self.name = name
        self.reason = reason
    }
}
