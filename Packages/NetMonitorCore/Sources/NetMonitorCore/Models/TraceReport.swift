import Foundation

/// What a trace tells its reader: each hop as it is found, then how the trace ended, or that this device couldn't trace the route.
public enum TraceEvent: Sendable {
    case hop(TracerouteHop)
    /// `responseTime` is in milliseconds, when the target answered at all. `canAskRemote`: another server may be told of it.
    case routeUnknown(responseTime: Double?, canAskRemote: Bool)
    /// After the last hop, when the trace ended by itself; at the hop limit, `routeUnknown` follows if nobody answered.
    case ended(TraceEnd)
}

/// Where a route ends: at the target's own answer, its last hop, or at this many hops, before the target answered.
public enum TraceEnd: Sendable, Equatable { case target, hopLimit(Int) }

/// What came of asking another server for a route.
public enum RemoteTrace: Sendable {
    /// `end` is nil when nothing shows that the last hop is the target. At `.hopLimit`, later hops were left out.
    case route([TracerouteHop], place: String?, end: TraceEnd? = nil)
    /// The request never went out: the target may be on one of this device's own networks.
    case notSent
    /// Nor did this one: the name couldn't be looked up.
    case noAddress
    case failed
}

/// What a Traceroute page shows of one trace. Both apps draw it, so the rules and the words exist once (#811, #750, #752).
public struct TraceReport: Sendable {
    /// The name or address that was traced, and the one another server would be told.
    public let host: String
    /// Every row found; ``rows`` are the ones to list.
    public private(set) var hops: [TracerouteHop] = []
    /// Another server is being asked.
    public private(set) var isAsking = false
    private var unknown: (responseTime: Double?, canAskRemote: Bool)?
    private var note: String?
    /// The server's place, once the rows are its own.
    private var remote: (Bool, place: String?) = (false, nil)
    private var hasEnded = false
    private var ending: TraceEnd?

    public init(host: String) {
        self.host = host
    }

    public mutating func add(_ event: TraceEvent) {
        switch event {
        case .hop(let hop): hops.append(hop)
        case .routeUnknown(let responseTime, let canAskRemote):
            hops = []
            unknown = (responseTime, canAskRemote)
        case .ended(let how): ending = how
        }
    }

    /// The trace ended by itself. One that was stopped keeps its rows as they are.
    public mutating func end() {
        hasEnded = true
    }

    /// - Returns: whether to ask: not twice, and only when it was offered.
    public mutating func startAsking() -> Bool {
        guard offer != nil else { return false }
        (isAsking, note) = (true, nil)
        return true
    }

    /// `nil` when the request was stopped: the offer comes back.
    public mutating func take(_ answer: RemoteTrace?) {
        isAsking = false
        switch answer {
        case .route(let route, _, .hopLimit(let limit)?) where route.allSatisfy(\.isTimeout):
            note = "check-host.net got no reply up to hop \(limit). Raise Max Hops to see its route."
        case .route(let route, let place, let end): (hops, unknown, remote, ending) = (route, nil, (true, place), end)
        case .notSent: (unknown, note) = ((unknown?.responseTime, false), "Nothing was sent. This address may be on your own network.")
        case .noAddress: note = "Nothing was sent. The name couldn't be looked up."
        case .failed: note = "check-host.net didn't return a route."
        case nil: break
        }
    }

    /// Nothing has come of the trace so far.
    public var isEmpty: Bool { hops.isEmpty && unknown == nil }

    /// The hop at which the target itself answered: the only one to mark as reached.
    public var targetID: UUID? { ending == .target ? hops.last?.id : nil }

    /// What "Explain" is asked about: every row found, and whose they are.
    public var insight: InsightRequest? {
        hops.isEmpty ? nil : ToolInsightBuilder.traceroute(host: host, hops: hops, origin: origin)
    }

    /// The rows to list. Silent ones at the end of a finished trace are one line in ``texts``.
    public var rows: [TracerouteHop] {
        hasEnded ? hops.dropLast(silentAtEnd) : hops
    }

    private var silentAtEnd: Int {
        hops.reversed().prefix(while: \.isTimeout).count
    }

    /// Above the rows, when they are another server's.
    public var origin: String? {
        remote.0 ? "Traced by check-host.net from \(remote.place ?? "one of its servers"), not from this device." : nil
    }

    /// What there is to say apart from the rows, in order.
    public var texts: [String] {
        if isAsking { return ["Asking check-host.net. This can take up to a minute."] }
        var cut: String?
        if case .hopLimit(let limit)? = ending {
            cut = remote.0 ? "Hops after \(limit) aren't shown (Max Hops)." : "Stopped at Max Hops (\(limit)) before the target answered."
        }
        guard let unknown else {
            return [hasEnded && silentAtEnd > 0 ? "No reply after hop \(rows.last?.hopNumber ?? 0)" : nil, cut].compactMap { $0 }
        }
        let reachable = unknown.responseTime.map { "\(host) is reachable. It answered in \(String(format: "%.0f", $0)) ms." }
        return ["This device couldn't trace the route.", reachable, cut, note].compactMap { $0 }
    }

    /// Above the button "Trace from another server"; nil when there is no button.
    public var offer: String? {
        unknown?.canAskRemote == true && !isAsking ? "check-host.net will receive the name or address you typed: \(host)" : nil
    }

    /// For the footer and the activity log. Every hop counts, also the silent ones at the end that aren't listed.
    public var summary: String {
        guard unknown == nil else { return "Route unknown" }
        let count = "\(hops.count) \(hops.count == 1 ? "hop" : "hops")"
        return remote.0 ? "\(count) from \(remote.place ?? "check-host.net")" : count
    }
}
