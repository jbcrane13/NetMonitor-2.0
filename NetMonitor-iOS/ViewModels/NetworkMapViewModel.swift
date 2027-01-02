import Foundation
import NetMonitorCore
import NetworkScanKit

@MainActor
@Observable
final class NetworkMapViewModel {
    enum GatewayTone {
        case neutral, warning, success
    }

    var selectedDeviceIP: String?
    private let networkProfileManager: NetworkProfileManager
    private let pingService: any PingServiceProtocol
    private let userDefaults: UserDefaults
    private let reviewPrompt: ReviewPromptPolicy?
    private var hasCheckedGateway: Bool?
    /// The last ping of another network's gateway (#1071). Nil until it ends.
    private var otherGateway: (ip: String, replied: Bool)?
    private var otherGatewayCheck: Task<Void, Never>?
    private let joinClock: NetworkJoinClock
    /// Where the phone was when each gateway was last asked (#1115): an answer counts only there.
    private var gatewayPlace: JoinToken
    private var otherGatewayAsked: (ip: String, place: JoinToken)?
    private var gatewayCheck: Task<Void, Never>?
    /// The detected gateway is another network's: off the card until the next answer.
    private var hidesGateway = false

    let deviceDiscoveryService: any DeviceDiscoveryServiceProtocol
    let gatewayService: any GatewayServiceProtocol
    let bonjourService: any BonjourDiscoveryServiceProtocol
    let macConnectionService: any MacConnectionServiceProtocol

    private(set) var availableNetworks: [NetworkProfile] = []
    private(set) var selectedNetworkID: UUID?

    var selectedNetwork: NetworkProfile? {
        guard let selectedNetworkID else { return nil }
        return availableNetworks.first { $0.id == selectedNetworkID }
    }

    var activeNetwork: NetworkProfile? {
        selectedNetwork
            ?? networkProfileManager.activeProfile
            ?? availableNetworks.first(where: { $0.isLocal })
            ?? availableNetworks.first
    }

    init(
        deviceDiscoveryService: any DeviceDiscoveryServiceProtocol = DeviceDiscoveryService.shared,
        gatewayService: any GatewayServiceProtocol = GatewayService(),
        bonjourService: any BonjourDiscoveryServiceProtocol = BonjourDiscoveryService(),
        macConnectionService: any MacConnectionServiceProtocol = MacConnectionService.shared,
        networkProfileManager: NetworkProfileManager = NetworkProfileManager(),
        pingService: any PingServiceProtocol = UITestBootstrap.pingService ?? PingService(),
        userDefaults: UserDefaults = .standard,
        reviewPrompt: ReviewPromptPolicy? = nil,
        joinClock: NetworkJoinClock = .shared
    ) {
        self.deviceDiscoveryService = deviceDiscoveryService
        self.gatewayService = gatewayService
        self.bonjourService = bonjourService
        self.macConnectionService = macConnectionService
        self.networkProfileManager = networkProfileManager
        self.pingService = pingService
        self.userDefaults = userDefaults
        self.reviewPrompt = reviewPrompt
        self.joinClock = joinClock
        gatewayPlace = joinClock.token(for: networkProfileManager.localProfile?.id)

        refreshAvailableNetworks()
        restoreSelectedNetwork(
            userDefaults: userDefaults,
            availableNetworks: availableNetworks,
            networkProfileManager: networkProfileManager,
            selectedNetworkID: &selectedNetworkID
        )
    }

    var discoveredDevices: [DiscoveredDevice] {
        let serviceDevices = scopedDevices(from: deviceDiscoveryService.discoveredDevices)
        if !serviceDevices.isEmpty {
            return serviceDevices
        }
        return scopedDevices(from: deviceDiscoveryService.cachedDevices(for: activeNetwork))
    }

    /// The saved rows that are in a group (#594), from the view's query: the map shows each such
    /// device once. Set through ``showGroups(_:)``.
    private(set) var groupedRows: [LocalDevice] = []

    /// The view's query of grouped rows changed.
    func showGroups(_ rows: [LocalDevice]) {
        groupedRows = rows
    }

    /// The map's nodes: the scan's devices, a saved device of several interfaces once (#594).
    var nodes: [DiscoveredDevice] {
        ScanDeviceGroups.onePerDevice(discoveredDevices, grouped: groupedRows)
    }

    var isScanning: Bool {
        deviceDiscoveryService.isScanning
    }

    /// The map's note when its network's last scan is older than the grace interval (#583): its
    /// nodes are that scan's, so they are not online now. Nil while scanning, with no nodes, or
    /// when the scan is recent.
    func notCheckedRecentlyNote(_ presence: PresenceSnapshot) -> String? {
        let devices = discoveredDevices
        guard !isScanning, !devices.isEmpty else { return nil }
        let network = devices.lazy.compactMap(\.networkProfileID).first ?? activeNetwork?.id
        guard !presence.isNetworkChecked(network) else { return nil }
        let lastScan = presence.lastScan(for: network)
        return lastScan.map { "Not checked recently · last scan \(PresenceFreshness.relativeText(since: $0, now: presence.now))" }
            ?? "Not checked recently · scan to update"
    }

    /// Why the last scan didn't run: the phone had no local network (#919). Nil while one runs, and on a network
    /// added by hand or sent by the Mac, which scans without one.
    var noLocalNetworkNote: String? {
        guard deviceDiscoveryService.lastScanLackedNetwork, !isScanning, activeNetwork?.isLocal != false else { return nil }
        return "No local network, so this device didn't scan. Scan again on Wi-Fi."
    }

    var scanProgress: Double {
        deviceDiscoveryService.scanProgress
    }

    // periphery:ignore
    var scanPhaseText: String {
        let phase = deviceDiscoveryService.scanPhase
        switch phase {
        case .tcpProbe:
            return "Scanning… \(Int(deviceDiscoveryService.scanProgress * 100))%"
        case .idle, .done:
            return ""
        default:
            return phase.rawValue
        }
    }

    var deviceCount: Int {
        nodes.count
    }

    var gatewayHeader: (text: String, tone: GatewayTone) {
        if let otherGatewayIP {
            guard let otherGateway, otherGateway.ip == otherGatewayIP else { return ("Gateway: Checking…", .neutral) }
            return otherGateway.replied ? ("Gateway: Reachable", .success) : ("Gateway: No reply", .warning)
        }
        guard hasCheckedGateway ?? (gateway != nil), !gatewayService.isLoading, !hidesGateway else { return ("Gateway: Checking…", .neutral) }
        guard let gateway else { return ("No gateway found", .warning) }
        let suffix = gateway.isAssumed ? " (guessed)" : ""
        if gateway.latency == nil { return ("Gateway: No reply\(suffix)", .warning) }
        return gateway.isAssumed ? ("Gateway: Reachable (guessed)", .warning) : ("Gateway: Reachable", .success)
    }

    var gateway: GatewayInfo? {
        otherGatewayIP.map { GatewayInfo(ipAddress: $0) } ?? ownGateway
    }

    private var ownGateway: GatewayInfo? {
        hidesGateway ? nil : gatewayService.gateway
    }

    /// The saved gateway of a network the phone isn't on (#1071). Nil when it has the detected gateway's
    /// address, and on the phone's own network, whose saved gateway is only a guess.
    private var otherGatewayIP: String? {
        guard let network = activeNetwork, !network.isLocal, network.gatewayIP != ownGateway?.ipAddress else { return nil }
        return network.gatewayIP
    }

    // periphery:ignore
    var activeNetworkLastScanned: Date? {
        activeNetwork?.lastScanned
    }

    var activeNetworkDeviceCount: Int? {
        // The list on screen is the truth: an automatic rescan after a network change
        // fills it without writing the profile's scan metadata.
        let scanned = scopedDevices(from: deviceDiscoveryService.discoveredDevices)
        let live = ScanDeviceGroups.onePerDevice(scanned, grouped: groupedRows).count
        return live > 0 ? live : activeNetwork?.deviceCount
    }

    // periphery:ignore
    var activeNetworkGatewayReachable: Bool? {
        activeNetwork?.gatewayReachable
    }

    // periphery:ignore
    var isShowingStaleActiveNetworkData: Bool {
        (activeNetwork?.gatewayReachable == false) && (activeNetwork?.lastScanned != nil)
    }

    var bonjourServices: [BonjourService] {
        bonjourService.discoveredServices
    }

    func startScan(forceRefresh: Bool = false) async {
        // Re-detect first: after a move to another network the stored local profile still
        // describes the old one, and scanning it would only find (and keep) its devices.
        refreshAvailableNetworks()
        await checkGateways(again: forceRefresh)

        // Skip device scan if we already have cached results and not forcing refresh
        if !forceRefresh, !discoveredDevices.isEmpty {
            return
        }
        let profile = activeNetwork
        let dropped = deviceDiscoveryService.droppedScanCount
        await deviceDiscoveryService.scanNetwork(profile: profile)
        // A scan dropped because its token went stale leaves no trace (#628).
        guard deviceDiscoveryService.droppedScanCount == dropped, deviceDiscoveryService.lastScanIsCurrent else { return }
        updateScanMetadata(for: profile)
        reviewPrompt?.recordScanCompleted()
    }

    func stopScan() {
        deviceDiscoveryService.stopScan()
    }

    func selectDevice(_ ip: String?) {
        selectedDeviceIP = selectedDeviceIP == ip ? nil : ip
    }

    func startBonjourDiscovery() {
        bonjourService.startDiscovery(serviceType: nil)
    }

    func stopBonjourDiscovery() {
        bonjourService.stopDiscovery()
    }

    // periphery:ignore
    func refresh() async {
        await startScan(forceRefresh: true)
    }

    func refreshAvailableNetworks() {
        networkProfileManager.detectLocalNetwork()
        availableNetworks = networkProfileManager.profiles.sorted(by: sortProfiles)
        if let selectedNetworkID, !availableNetworks.contains(where: { $0.id == selectedNetworkID }) {
            clearSelectedNetwork()
        }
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
        await startScan(forceRefresh: true)
        return true
    }

    /// Adds a network profile after validating the gateway is reachable.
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

        await startScan(forceRefresh: true)
        return nil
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

    private var place: JoinToken {
        joinClock.token(for: networkProfileManager.localProfile?.id)
    }

    /// Checks both gateways: when asked to, without an answer, or when the phone has moved since it (#1115).
    func checkGateways(again: Bool = false) async {
        checkOtherGateway(again: again)
        hidesGateway = hidesGateway || place.networkID != gatewayPlace.networkID
        // One at a time: the old router's late answer can't replace the new one's. A Scan ends the running check (#1038).
        while let gatewayCheck {
            if again { gatewayCheck.cancel() }
            await gatewayCheck.value
        }
        guard again || hasCheckedGateway == false || gatewayService.gateway == nil || gatewayPlace != place else { return }
        gatewayPlace = place
        hasCheckedGateway = false
        let check = Task {
            await gatewayService.detectGateway()
            hasCheckedGateway = !Task.isCancelled
            hidesGateway = place.networkID != gatewayPlace.networkID
            gatewayCheck = nil
        }
        gatewayCheck = check
        await withTaskCancellationHandler { await check.value } onCancel: { check.cancel() }
    }

    /// Pings the gateway of a network the phone isn't on. In its own task: a silent one takes 4 s, which
    /// the scan shouldn't wait for, and leaving the Map shouldn't turn it into "No reply".
    private func checkOtherGateway(again: Bool) {
        guard let network = activeNetwork, !network.isLocal,
              again || otherGatewayAsked?.ip != network.gatewayIP || otherGatewayAsked?.place != place
        else { return }
        otherGateway = nil
        otherGatewayAsked = (network.gatewayIP, place)
        otherGatewayCheck?.cancel()
        otherGatewayCheck = Task {
            let replied = await isHostReachable(network.gatewayIP)
            if !Task.isCancelled { otherGateway = (network.gatewayIP, replied) }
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
