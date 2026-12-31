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
    private let now: @MainActor () -> Date
    private var lastLoggedGatewayLatency: Double?
    /// NO GATEWAY (#782).
    private var gatewayWatch = GatewayWatch()
    private let networkChanges: JoinGeneration
    private var lastLoggedWiFiSSID: String?
    /// The Auto-Refresh setting as last read (0 is Manual), kept here so the badge follows it (#722).
    private(set) var autoRefreshSetting = 0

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

    /// The network this device is on, like the gateway and Wi-Fi beside it, not the one selected on the Map (#1112).
    var activeNetwork: NetworkProfile? {
        selectedNetwork ?? networkProfileManager.localProfile
    }

    let networkMonitor: any NetworkMonitorServiceProtocol
    let wifiService: any WiFiInfoServiceProtocol
    let gatewayService: any GatewayServiceProtocol
    let publicIPService: any PublicIPServiceProtocol
    let deviceDiscoveryService: any DeviceDiscoveryServiceProtocol
    let macConnectionService: any MacConnectionServiceProtocol

    init(
        networkMonitor: any NetworkMonitorServiceProtocol = NetworkMonitorService.shared,
        wifiService: any WiFiInfoServiceProtocol = WiFiInfoService(),
        gatewayService: any GatewayServiceProtocol = GatewayService.uiTestFixture ?? GatewayService(),
        publicIPService: any PublicIPServiceProtocol = PublicIPService(),
        deviceDiscoveryService: any DeviceDiscoveryServiceProtocol = DeviceDiscoveryService.shared,
        macConnectionService: any MacConnectionServiceProtocol = MacConnectionService.shared,
        networkProfileManager: NetworkProfileManager = NetworkProfileManager(),
        pingService: any PingServiceProtocol = UITestBootstrap.pingService ?? PingService(),
        activityLog: ToolActivityLog = .shared,
        userDefaults: UserDefaults = .standard,
        reviewPrompt: ReviewPromptPolicy? = nil,
        deviceSummaries: SavedDeviceSummaryModel = .shared,
        now: @escaping @MainActor () -> Date = Date.init,
        networkChanges: JoinGeneration = NetworkJoinClock.countingGeneration()
    ) {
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
        self.now = now
        self.networkChanges = networkChanges
        self.sessionStartTime = Date()
        readAutoRefreshSetting()

        refreshAvailableNetworks()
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

    var gateway: GatewayInfo? {
        gatewayService.gateway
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

    /// Gateway latency in milliseconds for the iPad sidebar, which has no room to say it is a guess's (#1136).
    var gatewayLatency: Double? {
        gateway?.isAssumed == true ? nil : gateway?.latency
    }

    /// False on other tabs, and while Settings or the device list covers the Dashboard.
    var isDashboardOnScreen = false

    /// The iPad sidebar's gateway time (#1179). "—" off the Dashboard: it may be another network's.
    var sidebarGatewayText: String? {
        guard gateway != nil else { return nil }
        guard isDashboardOnScreen else { return "—" }
        return gatewayLatency.map { String(format: "%.0fms", $0) } ?? "—" // Rounded as the card does
    }

    /// Rolling latency history from GatewayService (for jitter visualization).
    var latencyHistory: [Double] {
        gatewayService.latencyHistory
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
            return UITestNetworkMove.isEnabled ? scopedDevices(from: uiTestFakeDeviceFeed.devices) : uiTestFakeDeviceFeed.devices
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

        let changes = networkChanges.value
        await gatewayService.detectGateway()
        // A cancelled probe hears nothing, which says nothing about the router.
        if !Task.isCancelled { gatewayWatch.note(gatewayService.gateway, changes: changes) }

        // Log gateway check — only on significant change
        if let gw = gatewayService.gateway {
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
                // A guess's reply time is not shown as the router's (#782).
                let latencyText = gw.latency.map { gw.isAssumed ? "—" : String(format: "%.0fms", $0) } ?? "timeout"
                activityLog.add(
                    tool: "Gateway",
                    target: gw.ipAddress,
                    result: gw.isAssumed ? "\(latencyText) (guessed gateway)" : latencyText,
                    success: gw.latency != nil
                )
            }
        }

        // Auto-refresh uses cache (5-min TTL); manual pull-to-refresh forces a fresh fetch
        await publicIPService.fetchPublicIP(forceRefresh: forceIP)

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
    // MARK: - Guessed gateway (#1136)

    /// Whether the router answered; nil for a guess, whose reply says nothing about the router.
    var checklistGatewayReachable: Bool? {
        gateway.flatMap { $0.isAssumed ? nil : $0.latency != nil }
    }

    /// The health card's gateway time; a dash when the address is a guess.
    var healthGatewayText: String? {
        guard let gateway, let latency = gateway.latency else { return nil }
        return gateway.isAssumed ? "Gateway —" : "Gateway \(String(format: "%.0f", latency))ms" // Rounded as the gateway card does
    }

    // MARK: - Home badge (#722)

    /// What the Home badge says the app is doing.
    var monitoringBadge: MonitoringBadgeState {
        .resolve(
            isConnected: isConnected,
            connectionType: connectionType,
            isScanning: isScanning,
            autoRefreshInterval: autoRefreshSetting,
            isGatewaySilent: gatewayWatch.isSilent(at: networkChanges.value)
        )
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
        // A screen left during its first refresh still gets here, cancelled (#1156). Checked before
        // the stop, so that it can't end a newer visit's loop.
        guard !Task.isCancelled else { return }
        stopAutoRefresh()
        syncMonitoringClock()
        autoRefreshTask = Task {
            var secondsSinceRefresh = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.settingsCheckInterval))
                guard !Task.isCancelled else { break }
                syncMonitoringClock()
                let interval = autoRefreshInterval
                // Manual mode: keep checking in case the user changes the setting.
                guard interval > 0 else {
                    secondsSinceRefresh = 0
                    continue
                }
                secondsSinceRefresh += Self.settingsCheckInterval
                guard secondsSinceRefresh >= interval else { continue }
                secondsSinceRefresh = 0
                await refresh()
            }
        }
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
