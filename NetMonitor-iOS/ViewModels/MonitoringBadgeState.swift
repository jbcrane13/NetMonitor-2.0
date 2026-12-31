import NetMonitorCore

/// What the Home badge says the app is doing right now (#722).
enum MonitoringBadgeState: Equatable, CaseIterable {
    /// No network path.
    case offline
    /// Cellular only: there is no local network to watch.
    case cellular
    /// A device scan is running.
    case scanning
    /// Auto-Refresh is Manual: nothing updates until the user refreshes.
    case manual
    /// The router that answered on this network has stopped (#782).
    case noGateway
    /// On a local network and refreshing on the Auto-Refresh interval.
    case live

    /// The word on the badge, and its accessibility label.
    var word: String {
        switch self {
        case .offline: "OFFLINE"
        case .cellular: "CELLULAR"
        case .scanning: "SCANNING"
        case .noGateway: "NO GATEWAY"
        case .manual: "MANUAL"
        case .live: "LIVE"
        }
    }

    /// Only a state in which the app is working on its own pulses.
    var isPulsing: Bool {
        self == .scanning || self == .live
    }

    /// The dot's colour: red with no path, grey when nothing runs by itself, green when it does.
    var status: StatusType {
        switch self {
        case .offline, .noGateway: .offline
        case .cellular, .manual: .unknown
        case .scanning, .live: .online
        }
    }

    /// The first that applies, in this order: offline, cellular, scanning, no gateway, manual, live. What stops
    /// the app watching the local network comes before what it is doing.
    /// - Parameter autoRefreshInterval: seconds between automatic refreshes; 0 is Manual.
    static func resolve(
        isConnected: Bool,
        connectionType: ConnectionType,
        isScanning: Bool,
        autoRefreshInterval: Int,
        isGatewaySilent: Bool = false
    ) -> MonitoringBadgeState {
        guard isConnected else { return .offline }
        if connectionType == .cellular { return .cellular }
        if isScanning { return .scanning }
        if isGatewaySilent { return .noGateway }
        return autoRefreshInterval > 0 ? .live : .manual
    }
}

/// Whether the router that answered on this network has stopped (#782).
/// Only a reply from a routed gateway arms it, so a router that never answers raises no alarm.
struct GatewayWatch {
    private var router: (address: String, changes: UInt64)?
    private var misses = 0

    /// `changes` counts path changes and returns from the background, read before `gateway` was measured:
    /// any change, or another routed address, forgets the router.
    mutating func note(_ gateway: GatewayInfo?, changes: UInt64) {
        let routed = gateway?.isAssumed == false ? gateway : nil
        if let router, router.changes != changes || (routed != nil && routed?.ipAddress != router.address) {
            self = GatewayWatch()
        }
        if let routed, routed.latency != nil {
            router = (routed.ipAddress, changes)
            misses = 0
        } else if let router {
            misses = gateway?.ipAddress == router.address && gateway?.latency != nil ? 0 : misses + 1
        }
    }

    /// Two refreshes in a row without an answer, on the network the router answered on.
    func isSilent(at changes: UInt64) -> Bool { router?.changes == changes && misses >= 2 }
}
