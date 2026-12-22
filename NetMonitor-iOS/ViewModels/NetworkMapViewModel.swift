import Foundation
import NetMonitorCore
import NetworkScanKit

@MainActor
@Observable
final class NetworkMapViewModel {
    var selectedDeviceIP: String?
    private let networkProfileManager: NetworkProfileManager
    private let pingService: any PingServiceProtocol
    private let userDefaults: UserDefaults
    private let reviewPrompt: ReviewPromptPolicy?
    private let discoveryRefresh: DiscoveryRefresh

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
        pingService: any PingServiceProtocol = PingService(),
        userDefaults: UserDefaults = .standard,
        reviewPrompt: ReviewPromptPolicy? = nil,
        discoveryRefresh: DiscoveryRefresh? = nil
    ) {
        self.deviceDiscoveryService = deviceDiscoveryService
        self.discoveryRefresh = discoveryRefresh ?? DiscoveryRefresh(discovery: deviceDiscoveryService)
        self.gatewayService = gatewayService
        self.bonjourService = bonjourService
        self.macConnectionService = macConnectionService
        self.networkProfileManager = networkProfileManager
        self.pingService = pingService
        self.userDefaults = userDefaults
        self.reviewPrompt = reviewPrompt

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

    var gateway: GatewayInfo? {
        gatewayService.gateway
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

    /// The Map came on screen (#718): its devices are scanned again when no scan has completed or
    /// the last one is five minutes old, whatever list is showing. The rule, and sharing a scan
    /// already running, are `DiscoveryRefresh`'s.
    func enterMap() async {
        refreshAvailableNetworks()
        // The summary card shows the gateway.
        if gatewayService.gateway == nil {
            await gatewayService.detectGateway()
        }
        // Another network picked for the Map is not the one the automatic scan covers: it is
        // scanned here when the Map has nothing of it to show.
        if let selectedNetwork, !selectedNetwork.isLocal {
            if discoveredDevices.isEmpty {
                await startScan()
            }
            return
        }
        await discoveryRefresh.request(.mapEntry)
    }

    /// Scans the Map's network now: the scan button, and a network picked or added.
    func startScan() async {
        // Re-detect first: after a move to another network the stored local profile still
        // describes the old one, and scanning it would only find (and keep) its devices.
        refreshAvailableNetworks()
        // The network picked now: another may be picked while the gateway is detected.
        let profile = activeNetwork

        // Detected again, because the gateway changes with the network.
        await gatewayService.detectGateway()

        // A scan dropped because its token went stale leaves no trace (#628), nor does one that
        // was stopped, nor a request cancelled while it waited for its turn.
        // Nor does one retracted since it finished: checked here, in the block that records it.
        guard let scanned = await discoveryRefresh.scanned(profile), discoveryRefresh.isCurrent(scanned.finished) else { return }
        // The network that was scanned: the phone may have moved while this waited its turn.
        updateScanMetadata(for: scanned.network, devices: scanned.finished.devices)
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

    /// The scan button: scans now. A tap during a scan does nothing, as the button shows that scan.
    func refresh() async {
        guard !isScanning else { return }
        await startScan()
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
        await startScan()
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

        await startScan()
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

    private func updateScanMetadata(for profile: NetworkProfile?, devices: [DiscoveredDevice]) {
        guard let profile else { return }
        // The devices that scan found, whatever has been scanned or picked since.
        let scoped = devices.filter { $0.networkProfileID == nil || $0.networkProfileID == profile.id }
        networkProfileManager.updateProfileScanInfo(
            id: profile.id,
            lastScanned: Date(),
            deviceCount: scoped.count,
            gatewayReachable: scoped.contains(where: { $0.ipAddress == profile.gatewayIP })
        )
        refreshAvailableNetworks()
    }
}
