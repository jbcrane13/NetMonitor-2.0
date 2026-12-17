import Foundation

/// What a device can read of which network it is on (#722): its own addresses and the gateway
/// its routing table names. Either may be unreadable, and then it is evidence of nothing.
public struct NetworkEvidence: Sendable, Equatable {
    public let addresses: String?
    public let routedGateway: String?

    public static let unreadable = NetworkEvidence(addresses: nil, routedGateway: nil)

    public init(addresses: String?, routedGateway: String?) {
        self.addresses = addresses
        self.routedGateway = routedGateway
    }

    public enum Comparison: Sendable, Equatable {
        /// Everything could be read both times and is equal.
        case same
        /// Something readable both times differs.
        case different
        /// Nothing readable differs, but not everything could be read: no proof either way.
        case unknown
    }

    /// Whatever both readings hold is compared, part by part: one part that differs is
    /// another network, and only every part matching is the same one.
    public func compared(to other: NetworkEvidence) -> Comparison {
        let parts = [(addresses, other.addresses), (routedGateway, other.routedGateway)]
        var allMatch = true
        for (mine, theirs) in parts {
            guard let mine, let theirs else {
                allMatch = false
                continue
            }
            if mine != theirs { return .different }
        }
        return allMatch ? .same : .unknown
    }

    /// This evidence with whatever it could not read taken from `other`.
    public func filled(from other: NetworkEvidence) -> NetworkEvidence {
        NetworkEvidence(addresses: addresses ?? other.addresses, routedGateway: routedGateway ?? other.routedGateway)
    }

    // MARK: - Stored form

    private static let separator = " via "

    /// One line of text for a defaults store; nil when nothing could be read.
    public var saved: String? {
        guard addresses != nil || routedGateway != nil else { return nil }
        return (addresses ?? "") + Self.separator + (routedGateway ?? "")
    }

    public init(saved: String?) {
        let parts = saved?.components(separatedBy: Self.separator) ?? []
        guard parts.count == 2 else {
            self = .unreadable
            return
        }
        self.init(addresses: parts[0].isEmpty ? nil : parts[0], routedGateway: parts[1].isEmpty ? nil : parts[1])
    }
}
