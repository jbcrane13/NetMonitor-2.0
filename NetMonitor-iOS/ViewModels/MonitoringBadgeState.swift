import NetMonitorCore

/// What the Home badge says the app is doing right now (#722).
enum MonitoringBadgeState: Equatable, CaseIterable {
    /// No network path.
    case offline
    /// Cellular only: there is no local network to watch.
    case cellular
    /// A device scan is running.
    case scanning
    /// The last finished refresh found no gateway on the local network, or the gateway that
    /// answered before did not.
    case noGateway
    /// Auto-Refresh is Manual: nothing updates until the user refreshes.
    case manual
    /// On a local network and refreshing on the Auto-Refresh interval.
    case live

    /// The word on the badge, and its accessibility label when only the dot fits.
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

    /// The dot's colour: red with no path, orange for a failed refresh, grey when nothing runs by
    /// itself, green when it does.
    var status: StatusType {
        switch self {
        case .offline: .offline
        case .noGateway: .idle
        case .cellular, .manual: .unknown
        case .scanning, .live: .online
        }
    }

    /// The first that applies, in this order: offline, cellular, scanning, no gateway, manual, live.
    /// What stops the app watching the local network comes before what it is doing, and what it
    /// is doing now before the result of its last refresh.
    /// - Parameters:
    ///   - autoRefreshInterval: seconds between automatic refreshes; 0 is Manual.
    ///   - gatewayFound: false when a routed gateway that answered on this network and path did not
    ///     answer the last finished refresh; nil when that refresh could name no gateway, and before one finishes.
    static func resolve(
        isConnected: Bool,
        connectionType: ConnectionType,
        isScanning: Bool,
        autoRefreshInterval: Int,
        gatewayFound: Bool?
    ) -> MonitoringBadgeState {
        guard isConnected else { return .offline }
        if connectionType == .cellular { return .cellular }
        if isScanning { return .scanning }
        if gatewayFound == false { return .noGateway }
        return autoRefreshInterval > 0 ? .live : .manual
    }
}
