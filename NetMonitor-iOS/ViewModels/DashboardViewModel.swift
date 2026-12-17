import Foundation
import NetMonitorCore
import SwiftUI
import NetworkScanKit

@MainActor
@Observable
final class DashboardViewModel {
    private(set) var isRefreshing = false
    private(set) var sessionStartTime: Date
    private var autoRefreshTask: Task<Void, Never>?
    private let networkProfileManager: NetworkProfileManager
    private let pingService: any PingServiceProtocol
    private let activityLog: ToolActivityLog
    private let userDefaults: UserDefaults
    private let reviewPrompt: ReviewPromptPolicy?
    /// The saved devices each reconciled scan found, counted as devices (#594).
    private let deviceSummaries: SavedDeviceSummaryModel
    private var autoRefreshStartedAt: Date?
    @ObservationIgnored private var secondsSinceRefresh = 0
    /// A join dropped the gateway result, so the loop should look again without waiting.
    @ObservationIgnored private var gatewayNeedsAnotherLook = false
    private let joinClock: NetworkJoinClock
    private let now: @MainActor () -> Date
    private var lastLoggedGatewayLatency: Double?
    private var lastLoggedWiFiSSID: String?
    /// The Auto-Refresh setting as last read (0 is Manual), kept here so the badge follows it (#722).
    private(set) var autoRefreshSetting = 0
    /// Whether the last finished refresh found a gateway, and the network it ran on; nil until
    /// one finishes (#722).
    private var gatewayResult: GatewayResult?
    /// The join clock as the last tick saw it (see `gatewayServiceNow`).
    private var joinSeen: JoinToken?
    /// Whether the service gave out a result when last asked. It can let one go with no join
    /// (the network came to read differently), which nothing observed would show.
    private var gatewayHeld = false
    /// The last gateway that answered on this network and path, so one that stops answering is
    /// told from one that never does.
    private var answeringGateway: AnsweringGateway?

    /// Deterministic device fixture for UI tests (see #318). Inert unless
    /// launched with `UITEST_FAKE_DEVICES=1`.
    private let uiTestFakeDeviceFeed = UITestFakeDeviceFeed()

    // MARK: - Network Selection

    /// Available network interfaces for scanning.
    private(set) var availableNetworks: [NetworkProfile] = []

    /// Currently selected network profile. `nil` means auto-detect (default behavior).
    private(set) var selectedNetworkID: UUID?

    var selectedNetwork: NetworkProfile? {
        guard let id = selectedNetworkID else { return nil }
        return availableNetworks.first { $0.id == id }
    }

    var activeNetwork: NetworkProfile? {
        selectedNetwork
            ?? networkProfileManager.activeProfile
            ?? availableNetworks.first(where: { $0.isLocal })
            ?? availableNetworks.first
    }

    let networkMonitor: any NetworkMonitorServiceProtocol
    let wifiService: any WiFiInfoServiceProtocol
    let gatewayService: any GatewayServiceProtocol
    let publicIPService: any PublicIPServiceProtocol
    let deviceDiscoveryService: any DeviceDiscoveryServiceProtocol
    let macConnectionService: any MacConnectionServiceProtocol
    /// What can be read now of which network the phone is on (#722).
    private let networkEvidence: @Sendable () -> NetworkEvidence

    init(
        networkMonitor: any NetworkMonitorServiceProtocol = NetworkMonitorService.shared,
        wifiService: any WiFiInfoServiceProtocol = WiFiInfoService(),
        gatewayService: any GatewayServiceProtocol = GatewayService(),
        publicIPService: any PublicIPServiceProtocol = PublicIPService(),
        deviceDiscoveryService: any DeviceDiscoveryServiceProtocol = DeviceDiscoveryService.shared,
        macConnectionService: any MacConnectionServiceProtocol = MacConnectionService.shared,
        networkProfileManager: NetworkProfileManager = NetworkProfileManager(),
        pingService: any PingServiceProtocol = PingService(),
        activityLog: ToolActivityLog = .shared,
        userDefaults: UserDefaults = .standard,
        reviewPrompt: ReviewPromptPolicy? = nil,
        deviceSummaries: SavedDeviceSummaryModel = .shared,
        joinClock: NetworkJoinClock = .shared,
        networkEvidence: @escaping @Sendable () -> NetworkEvidence = { GatewayService.evidenceNow() },
        now: @escaping @MainActor () -> Date = Date.init
    ) {
        self.networkEvidence = networkEvidence
        self.networkMonitor = networkMonitor
        self.wifiService = wifiService
        self.gatewayService = gatewayService
        self.publicIPService = publicIPService
        self.deviceDiscoveryService = deviceDiscoveryService
        self.macConnectionService = macConnectionService
        self.networkProfileManager = networkProfileManager
        self.pingService = pingService
        self.activityLog = activityLog
        self.userDefaults = userDefaults
        self.reviewPrompt = reviewPrompt
        self.deviceSummaries = deviceSummaries
        self.joinClock = joinClock
        self.now = now
        self.sessionStartTime = Date()
        readAutoRefreshSetting()

        refreshAvailableNetworks()
        restoreSelectedNetwork(
            userDefaults: userDefaults,
            availableNetworks: availableNetworks,
            networkProfileManager: networkProfileManager,
            selectedNetworkID: &selectedNetworkID
        )
        uiTestFakeDeviceFeed.startIfNeeded()
    }

    var isConnected: Bool {
        networkMonitor.isConnected
    }

    var connectionType: ConnectionType {
        networkMonitor.connectionType
    }

    var connectionStatusText: String {
        networkMonitor.statusText
    }

    var currentWiFi: WiFiInfo? {
        wifiService.currentWiFi
    }

    /// The routed gateway, or a guessed address: for showing an address.
    var gateway: GatewayInfo? {
        gatewayServiceNow.gateway
    }

    /// The gateway the routing table named; nil for a guessed address, which may not be a router.
    var routedGateway: GatewayInfo? {
        gatewayServiceNow.detection?.routedGateway
    }

    /// The gateway service, for what Home shows of it. The service gives out a result only on
    /// the network it was measured on, by a join clock that is not observed: reading the last
    /// join the tick saw makes Home read the service again after each join (#722).
    private var gatewayServiceNow: any GatewayServiceProtocol {
        _ = (joinSeen, gatewayHeld)
        return gatewayService
    }

    /// SF Symbol name for the current connection type (used by iPad sidebar)
    var connectionTypeIcon: String {
        connectionType.iconName
    }

    /// Human-readable network name for sidebar display
    var networkName: String {
        if let wifi = currentWiFi, !wifi.ssid.isEmpty {
            return wifi.ssid
        }
        if let network = activeNetwork {
            return network.displayName
        }
        return connectionType == .cellular ? "Cellular" : ""
    }

    /// Gateway latency in milliseconds (nil if not available)
    var gatewayLatency: Double? {
        routedGateway?.latency
    }

    /// Whether the router answered, for the Health Checks' Router row; nil when no router is known.
    var routerReachable: Bool? {
        routedGateway.map { $0.latency != nil }
    }

    /// Rolling latency history from GatewayService (for jitter visualization).
    var latencyHistory: [Double] {
        gatewayServiceNow.latencyHistory
    }

    /// Real-time anchor latencies (measured on refresh).
    private(set) var anchorLatencies: [String: Double] = [:]

    /// System DNS servers detected from the current network path.
    private(set) var systemDNS: String = "Detecting..."

    /// Recent real events from ToolActivityLog.
    var recentEvents: [ToolActivityItem] {
        Array(activityLog.entries.prefix(3))
    }

    var ispInfo: ISPInfo? {
        publicIPService.ispInfo
    }

    var discoveredDevices: [DiscoveredDevice] {
        if UITestFakeDeviceFeed.isEnabled {
            return uiTestFakeDeviceFeed.devices
        }
        let currentDevices = scopedDevices(from: deviceDiscoveryService.discoveredDevices)
        if !currentDevices.isEmpty {
            return currentDevices
        }
        return scopedDevices(from: deviceDiscoveryService.cachedDevices(for: activeNetwork))
    }

    /// The network whose saved rows the device list and card show (#583): the one the scan's
    /// devices were stamped with, else the active network.
    var deviceNetworkID: UUID? {
        discoveredDevices.lazy.compactMap(\.networkProfileID).first ?? activeNetwork?.id
    }

    /// The devices the network's latest reconciled scan found, a device of several interfaces
    /// once (#594); the scan's own list until a scan of it has been saved.
    var deviceCount: Int {
        deviceSummaries.count(for: deviceNetworkID) ?? discoveredDevices.count
    }

    var lastScanDate: Date? {
        deviceDiscoveryService.lastScanDate
    }

    var isScanning: Bool {
        deviceDiscoveryService.isScanning
    }

    var scanProgress: Double {
        deviceDiscoveryService.scanProgress
    }

    var scanPhase: ScanDisplayPhase {
        deviceDiscoveryService.scanPhase
    }

    var sessionDuration: String {
        let interval = Date().timeIntervalSince(sessionStartTime)
        let hours = Int(interval) / 3600
        let minutes = (Int(interval) % 3600) / 60

        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }

    func refresh(forceIP: Bool = false) async {
        // Settings may have changed the interval while the dashboard was covered.
        readAutoRefreshSetting()
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        wifiService.refreshWiFiInfo()
        detectSystemDNS()

        // Log WiFi status on SSID change
        if let wifi = wifiService.currentWiFi, wifi.ssid != lastLoggedWiFiSSID {
            lastLoggedWiFiSSID = wifi.ssid
            var parts: [String] = []
            if let signal = wifi.signalStrength {
                parts.append("\(signal)% signal")
            }
            if let sec = wifi.securityType {
                parts.append(sec)
            }
            activityLog.add(
                tool: "WiFi",
                target: wifi.ssid,
                result: parts.isEmpty ? "Connected" : parts.joined(separator: " • "),
                success: true
            )
        }

        // Once Home has gone, the rest of the refresh (the activity line, the public IP, the
        // anchors) does not go on offscreen.
        let look = await lookForGateway()
        if look == .cutShort { return }

        // Log gateway check — only on significant change, and only what this look found
        if look == .finished, let gw = routedGateway {
            let shouldLog: Bool
            if let latency = gw.latency, let last = lastLoggedGatewayLatency {
                // Log if latency changed by >30% or crossed a threshold
                let delta = abs(latency - last) / max(last, 1)
                shouldLog = delta > 0.3 || (last < 50 && latency >= 50) || (last >= 50 && latency < 50)
            } else {
                // State change (nil ↔ non-nil) — always log
                shouldLog = (gw.latency == nil) != (lastLoggedGatewayLatency == nil)
                    || lastLoggedGatewayLatency == nil
            }
            if shouldLog {
                lastLoggedGatewayLatency = gw.latency
                let latencyText = gw.latency.map { String(format: "%.0fms", $0) } ?? "timeout"
                activityLog.add(
                    tool: "Gateway",
                    target: gw.ipAddress,
                    result: latencyText,
                    success: gw.latency != nil
                )
            }
        }

        // Auto-refresh uses cache (5-min TTL); manual pull-to-refresh forces a fresh fetch
        await publicIPService.fetchPublicIP(forceRefresh: forceIP)
        guard !Task.isCancelled else { return }

        // Measure anchor latencies in background (don't block refresh)
        Task { await measureAnchors() }
    }

    /// Detect system DNS servers from the current network path.
    private func detectSystemDNS() {
        var servers: [String] = []
        // Read from resolv.conf (works on iOS)
        if let contents = try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8) {
            for line in contents.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("nameserver ") {
                    let server = trimmed.replacingOccurrences(of: "nameserver ", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    if !server.isEmpty {
                        servers.append(server)
                    }
                }
            }
        }
        systemDNS = servers.isEmpty ? "Auto" : servers.prefix(2).joined(separator: ", ")
    }

    /// Ping well-known anchors to show real external latency.
    /// Pings run concurrently via `withTaskGroup` so worst-case latency is bounded by
    /// the slowest single anchor instead of the sum across all anchors.
    ///
    /// Each anchor gets up to 2 attempts — a single dropped or late reply shouldn't
    /// blank an anchor for a whole refresh cycle. A failed attempt (both retries miss)
    /// keeps the anchor's last known-good value rather than overwriting it with nil,
    /// so a transient miss doesn't hide a value that was reachable moments ago.
    private func measureAnchors() async {
        let anchors = ["Google": "8.8.8.8", "Cloudflare": "1.1.1.1", "Apple": "17.253.144.10"]

        let results = await withTaskGroup(of: (String, Double?).self) { [pingService] group in
            for (name, host) in anchors {
                group.addTask {
                    for _ in 0..<2 {
                        let stream = await pingService.ping(host: host, count: 1, timeout: 2)
                        for await result in stream where !result.isTimeout {
                            return (name, result.time)
                        }
                    }
                    return (name, nil)
                }
            }
            var collected: [(String, Double?)] = []
            for await result in group {
                collected.append(result)
            }
            return collected
        }

        for (name, latency) in results where latency != nil {
            anchorLatencies[name] = latency
        }

        // Log a summary event for this round's anchors (not the cumulative kept-value dict,
        // which may still hold a stale value for an anchor that just failed).
        let reachable = results.compactMap(\.1)
        if !reachable.isEmpty {
            let avg = reachable.reduce(0, +) / Double(reachable.count)
            activityLog.add(
                tool: "Internet",
                target: "Anchors",
                result: String(format: "%.0fms avg (%d/%d)", avg, reachable.count, results.count),
                success: true
            )
        }
    }

    func refreshAvailableNetworks() {
        networkProfileManager.detectLocalNetwork()
        availableNetworks = networkProfileManager.profiles.sorted(by: sortProfiles)
        if let selectedNetworkID, !availableNetworks.contains(where: { $0.id == selectedNetworkID }) {
            clearSelectedNetwork()
        }
    }

    func startDeviceScan() async {
        // Re-detect first: after a move to another network the stored local profile still
        // describes the old one, and scanning it would only find (and keep) its devices.
        refreshAvailableNetworks()
        let profile = activeNetwork
        let dropped = deviceDiscoveryService.droppedScanCount
        await deviceDiscoveryService.scanNetwork(profile: profile)
        // A scan dropped because its token went stale leaves no trace (#628).
        guard deviceDiscoveryService.droppedScanCount == dropped, deviceDiscoveryService.lastScanIsCurrent else { return }
        updateScanMetadata(for: profile)

        let scoped = scopedDevices(from: deviceDiscoveryService.discoveredDevices)
        let count = scoped.count
        activityLog.add(
            tool: "Scan",
            target: profile?.displayName ?? "Local Network",
            result: "\(count) devices found",
            success: count > 0
        )

        // The widget's count and top three are published once the scan is saved, from the saved
        // devices (`SavedDeviceSummaryModel`, #594).

        reviewPrompt?.recordScanCompleted()
    }

    var needsLocationPermission: Bool {
        !wifiService.isLocationAuthorized
    }

    @discardableResult
    func selectNetwork(id: UUID?) async -> Bool {
        if selectedNetworkID == id {
            return true
        }

        if let id {
            if !availableNetworks.contains(where: { $0.id == id }) {
                refreshAvailableNetworks()
            }

            guard networkProfileManager.switchProfile(id: id) else {
                return false
            }

            selectedNetworkID = id
            persistSelectedNetwork()
        } else {
            networkProfileManager.detectLocalNetwork()
            if let localID = networkProfileManager.localProfile?.id {
                _ = networkProfileManager.switchProfile(id: localID)
            }
            clearSelectedNetwork()
        }

        await startDeviceScan()
        return true
    }

    /// Adds a network profile after validating that the target gateway is reachable over ICMP/TCP ping.
    /// - Returns: `nil` on success, or a user-facing error message.
    func addNetworkProfile(gateway: String, subnet: String, name: String) async -> String? {
        let trimmedGateway = gateway.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSubnet = subnet.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedGateway.isEmpty, !trimmedSubnet.isEmpty else {
            return "Gateway and CIDR are required."
        }

        let isReachable = await isHostReachable(trimmedGateway)
        guard isReachable else {
            return "Gateway did not respond to ICMP validation."
        }

        guard let profile = networkProfileManager.addProfile(
            gateway: trimmedGateway,
            subnet: trimmedSubnet,
            name: trimmedName
        ) else {
            return "Invalid network details. Check gateway IP and CIDR."
        }

        refreshAvailableNetworks()
        _ = networkProfileManager.switchProfile(id: profile.id)
        selectedNetworkID = profile.id
        persistSelectedNetwork()

        await deviceDiscoveryService.scanNetwork(profile: profile)
        return nil
    }
}

// MARK: - Auto-Refresh and helpers

// An extension in this file keeps the class body within the type length limit.
extension DashboardViewModel {
    // MARK: - Home badge (#722)

    /// What the Home badge says the app is doing.
    var monitoringBadge: MonitoringBadgeState {
        .resolve(
            isConnected: isConnected,
            connectionType: connectionType,
            isScanning: isScanning,
            autoRefreshInterval: autoRefreshSetting,
            gatewayFound: lastRefreshFoundGateway
        )
    }

    /// What a refresh learned about the gateway, with the network it was measured on.
    private struct GatewayResult {
        /// false when a routed gateway that answered on this network and path did not answer
        /// this time. nil when the routing table named no gateway: the look claims nothing,
        /// but still belongs to the network it was made on.
        let found: Bool?
        /// Taken before the detection started: any join since makes the result another network's.
        let join: JoinToken
        /// What could be read of the network then: a part that reads differently now does too.
        let evidence: NetworkEvidence
        let isConnected: Bool
        let connectionType: ConnectionType
    }

    /// Whether the last finished refresh found the gateway answering (see `GatewayResult.found`);
    /// nil until one finishes, and once the phone is no longer on the network it ran on. The
    /// join says so for a move between two networks of one type; the path says so at once,
    /// since the view observes it.
    private var lastRefreshFoundGateway: Bool? {
        currentGatewayResult?.found
    }

    /// The last result, while the phone is still on the network and path it was made on.
    private var currentGatewayResult: GatewayResult? {
        guard let result = gatewayResult, joinClock.isCurrent(result.join),
              result.isConnected == isConnected, result.connectionType == connectionType,
              result.evidence.compared(to: networkEvidence()) != .different
        else {
            return nil
        }
        return result
    }

    private struct AnsweringGateway {
        let ip: String
        let join: JoinToken
        let evidence: NetworkEvidence
        let isConnected: Bool
        let connectionType: ConnectionType
    }

    /// A routed gateway's address is still known when the router is down: so one that answered
    /// before on this network and path and did not this time counts as not found. One that has
    /// never answered may only ignore pings. A look that named no routed gateway says nothing
    /// either way, and leaves an earlier answer on this network and path standing. A detection
    /// the phone changed network or path during describes neither and is dropped: the path
    /// monitor's first report is not a join, so the path is compared too.
    private func recordGatewayResult(
        startedUnder join: JoinToken, on path: (isConnected: Bool, connectionType: ConnectionType), evidence: NetworkEvidence
    ) {
        guard joinClock.isCurrent(join), path == (isConnected, connectionType), evidence.compared(to: networkEvidence()) != .different else {
            gatewayResult = nil
            answeringGateway = nil
            gatewayNeedsAnotherLook = true
            return
        }
        gatewayNeedsAnotherLook = false
        // An answer under another join, on another path, or where any part of the network read
        // differently is not this network's history: the same router address on another
        // network has not answered here.
        if let answered = answeringGateway,
           answered.join != join || (answered.isConnected, answered.connectionType) != path
           || answered.evidence.compared(to: evidence) == .different {
            answeringGateway = nil
        }
        var found: Bool?
        if let router = gatewayService.detection?.routedGateway {
            if router.latency != nil {
                answeringGateway = AnsweringGateway(
                    ip: router.ipAddress, join: join, evidence: evidence, isConnected: path.isConnected, connectionType: path.connectionType
                )
            }
            found = router.latency != nil || router.ipAddress != answeringGateway?.ip
        }
        gatewayResult = GatewayResult(found: found, join: join, evidence: evidence, isConnected: isConnected, connectionType: connectionType)
    }

    private func readAutoRefreshSetting() {
        let interval = autoRefreshInterval
        // Assigned only on a change: the loop calls this every few seconds.
        if autoRefreshSetting != interval {
            autoRefreshSetting = interval
        }
    }

    // MARK: - Auto-Refresh

    /// How often the loop re-reads the auto-refresh setting, so a switch to or from
    /// Manual starts or stops the review prompt's monitoring clock within a few seconds.
    private static let settingsCheckInterval = 5

    private var autoRefreshInterval: Int {
        userDefaults.object(forKey: AppSettings.Keys.autoRefreshInterval) as? Int ?? 60
    }

    func startAutoRefresh() {
        stopAutoRefresh()
        syncMonitoringClock()
        secondsSinceRefresh = 0
        autoRefreshTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.settingsCheckInterval))
                guard !Task.isCancelled else { break }
                await autoRefreshTick()
            }
        }
    }

    /// One pass of the auto-refresh loop, every few seconds: refreshes once the interval is up, or
    /// at once when a network join dropped the last gateway result.
    func autoRefreshTick() async {
        syncMonitoringClock()
        let interval = autoRefreshInterval
        // Manual mode: keep checking in case the user changes the setting.
        guard interval > 0 else {
            secondsSinceRefresh = 0
            return
        }
        secondsSinceRefresh += Self.settingsCheckInterval
        guard gatewayNeedsAnotherLook || secondsSinceRefresh >= interval else { return }
        // A refresh already running would turn this one away: keep what is owed for the next pass.
        guard !isRefreshing else { return }
        gatewayNeedsAnotherLook = false
        secondsSinceRefresh = 0
        await refresh()
    }

    func stopAutoRefresh() {
        autoRefreshTask?.cancel()
        autoRefreshTask = nil
        recordMonitoringTime()
    }

    /// Time on the dashboard counts as monitoring for the review prompt (#337) only while
    /// automatic refresh is on: starts the clock when it is, and credits and stops it in Manual.
    func syncMonitoringClock() {
        readAutoRefreshSetting()
        dropGatewayResultFromAnotherNetwork()
        if autoRefreshInterval > 0 {
            if autoRefreshStartedAt == nil {
                autoRefreshStartedAt = now()
            }
        } else {
            recordMonitoringTime()
        }
    }

    private func recordMonitoringTime() {
        guard let start = autoRefreshStartedAt else { return }
        autoRefreshStartedAt = nil
        reviewPrompt?.recordMonitoring(duration: now().timeIntervalSince(start))
    }

    // MARK: - Private

    private func clearSelectedNetwork() {
        selectedNetworkID = nil
        persistSelectedNetwork()
    }

    private func persistSelectedNetwork() {
        if let selectedNetworkID {
            userDefaults.set(selectedNetworkID.uuidString, forKey: AppSettings.Keys.selectedNetworkProfileID)
        } else {
            userDefaults.removeObject(forKey: AppSettings.Keys.selectedNetworkProfileID)
        }
    }

    private func isHostReachable(_ host: String) async -> Bool {
        let pingStream = await pingService.ping(host: host, count: 2, timeout: 1.5)

        for await result in pingStream where !result.isTimeout {
            return true
        }

        return false
    }

    private func sortProfiles(_ lhs: NetworkProfile, _ rhs: NetworkProfile) -> Bool {
        if lhs.isLocal != rhs.isLocal {
            return lhs.isLocal
        }
        return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
    }

    private func scopedDevices(from devices: [DiscoveredDevice]) -> [DiscoveredDevice] {
        let activeProfileID = activeNetwork?.id
        return devices.filter { $0.networkProfileID == activeProfileID }
    }

    private func updateScanMetadata(for profile: NetworkProfile?) {
        guard let profile else { return }
        let scoped = scopedDevices(from: deviceDiscoveryService.discoveredDevices)
        networkProfileManager.updateProfileScanInfo(
            id: profile.id,
            lastScanned: Date(),
            deviceCount: scoped.count,
            gatewayReachable: scoped.contains(where: { $0.ipAddress == profile.gatewayIP })
        )
        refreshAvailableNetworks()
    }
}

// MARK: - Home on screen (#722)

extension DashboardViewModel {
    /// What the gateway card shows where the address goes. "Scanning…" is for a refresh that
    /// is running; with none, and no gateway to show, the card says how to look. In Manual
    /// nothing looks by itself.
    var gatewayAddressText: String {
        gateway?.ipAddress ?? (isRefreshing ? "Scanning…" : "Pull to refresh")
    }

    /// Home appeared: one refresh, then the auto-refresh loop. If Home went away during the
    /// refresh (the view's task is cancelled and `stopAutoRefresh()` has run), nothing starts;
    /// false then, so the view starts nothing more either.
    @discardableResult
    func refreshThenStartAutoRefresh() async -> Bool {
        await refresh(forceIP: true)
        guard !Task.isCancelled else { return false }
        startAutoRefresh()
        return true
    }

    /// Whether the auto-refresh loop is running, and whether time on Home is being counted as
    /// monitoring: both only while Home is on screen.
    var isAutoRefreshing: Bool {
        autoRefreshTask != nil
    }

    var isCountingMonitoringTime: Bool {
        autoRefreshStartedAt != nil
    }

    /// The join clock is not observed, so the loop drops another network's result within a few
    /// seconds and the badge redraws; with automatic refresh on, it then looks again. So too for
    /// a result from another path: the launch refresh can finish before the path monitor's first
    /// report, which is not a join.
    private func dropGatewayResultFromAnotherNetwork() {
        let join = joinClock.token(for: nil)
        if joinSeen != join {
            joinSeen = join
        }
        let held = gatewayService.detection != nil
        if held != gatewayHeld {
            if gatewayHeld {
                // The service let its result go: what Home made of it goes too.
                gatewayResult = nil
                answeringGateway = nil
                gatewayNeedsAnotherLook = true
            }
            gatewayHeld = held
        }
        if gatewayResult != nil, currentGatewayResult == nil {
            gatewayResult = nil
            answeringGateway = nil
            gatewayNeedsAnotherLook = true
        }
    }

    private enum GatewayLook {
        /// Home went away while the probe was out.
        case cutShort
        /// The service dropped the probe: the network changed while it was out.
        case dropped
        case finished
    }

    /// One look for the gateway, as part of a refresh.
    private func lookForGateway() async -> GatewayLook {
        let join = joinClock.token(for: nil)
        let path = (isConnected: isConnected, connectionType: connectionType)
        let evidence = networkEvidence()
        let found = await gatewayService.detectGateway()
        if Task.isCancelled {
            // A probe cut short says nothing about the router, so what was known stands and
            // the look is still owed.
            gatewayNeedsAnotherLook = true
            return .cutShort
        }
        gatewayHeld = gatewayService.detection != nil
        guard found != nil else {
            gatewayNeedsAnotherLook = true
            return .dropped
        }
        recordGatewayResult(startedUnder: join, on: path, evidence: evidence)
        return .finished
    }
}
