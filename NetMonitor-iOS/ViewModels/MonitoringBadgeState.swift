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
    /// On a local network and refreshing on the Auto-Refresh interval.
    case live

    /// The word on the badge, and its accessibility label when only the dot fits.
    var word: String {
        switch self {
        case .offline: "OFFLINE"
        case .cellular: "CELLULAR"
        case .scanning: "SCANNING"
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
        case .offline: .offline
        case .cellular, .manual: .unknown
        case .scanning, .live: .online
        }
    }

    /// The first that applies, in this order: offline, cellular, scanning, manual, live. What stops
    /// the app watching the local network comes before what it is doing.
    /// - Parameter autoRefreshInterval: seconds between automatic refreshes; 0 is Manual.
    static func resolve(
        isConnected: Bool,
        connectionType: ConnectionType,
        isScanning: Bool,
        autoRefreshInterval: Int
    ) -> MonitoringBadgeState {
        guard isConnected else { return .offline }
        if connectionType == .cellular { return .cellular }
        if isScanning { return .scanning }
        return autoRefreshInterval > 0 ? .live : .manual
    }
}
