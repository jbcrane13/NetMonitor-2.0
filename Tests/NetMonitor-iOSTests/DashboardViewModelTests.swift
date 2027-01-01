import Testing
import Foundation
import Observation
import os
@testable import NetMonitor_iOS
import NetMonitorCore
import NetworkScanKit

@MainActor
struct DashboardViewModelTests {

    func makeVM(
        networkMonitor: MockNetworkMonitorService = MockNetworkMonitorService(),
        wifiService: MockWiFiInfoService = MockWiFiInfoService(),
        gatewayService: MockGatewayService = MockGatewayService(),
        publicIPService: MockPublicIPService = MockPublicIPService(),
        deviceDiscovery: any DeviceDiscoveryServiceProtocol = MockDeviceDiscoveryService(),
        macConnection: MockMacConnectionService = MockMacConnectionService(),
        pingService: any PingServiceProtocol = MockPingService(),
        networkProfileManager: NetworkProfileManager? = nil,
        userDefaults: UserDefaults? = nil
    ) -> DashboardViewModel {
        let defaults = userDefaults ?? makeUserDefaults()
        let manager = networkProfileManager ?? NetworkProfileManager(
            userDefaults: defaults,
            activeProfilesProvider: { [] }
        )

        return DashboardViewModel(
            networkMonitor: networkMonitor,
            wifiService: wifiService,
            gatewayService: gatewayService,
            publicIPService: publicIPService,
            deviceDiscoveryService: deviceDiscovery,
            macConnectionService: macConnection,
            networkProfileManager: manager,
            pingService: pingService,
            userDefaults: defaults
        )
    }

    func makeUserDefaults() -> UserDefaults {
        let suiteName = "DashboardViewModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test func isConnectedDelegatesToNetworkMonitor() {
        let monitor = MockNetworkMonitorService()
        monitor.isConnected = true
        let vm = makeVM(networkMonitor: monitor)
        #expect(vm.isConnected == true)

        monitor.isConnected = false
        #expect(vm.isConnected == false)
    }

    @Test func connectionTypeDelegatesToNetworkMonitor() {
        let monitor = MockNetworkMonitorService()
        monitor.connectionType = .cellular
        let vm = makeVM(networkMonitor: monitor)
        #expect(vm.connectionType == .cellular)
    }

    @Test func connectionStatusTextDelegatesToNetworkMonitor() {
        let monitor = MockNetworkMonitorService()
        monitor.statusText = "No Connection"
        let vm = makeVM(networkMonitor: monitor)
        #expect(vm.connectionStatusText == "No Connection")
    }

    @Test func currentWiFiDelegatesToWiFiService() {
        let wifiService = MockWiFiInfoService()
        let vm = makeVM(wifiService: wifiService)
        #expect(vm.currentWiFi == nil)

        wifiService.currentWiFi = WiFiInfo(ssid: "MyNetwork")
        #expect(vm.currentWiFi?.ssid == "MyNetwork")
    }

    @Test func gatewayDelegatesToGatewayService() {
        let gatewayService = MockGatewayService()
        let vm = makeVM(gatewayService: gatewayService)
        #expect(vm.gateway == nil)

        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1")
        #expect(vm.gateway?.ipAddress == "192.168.1.1")
    }

    @Test func ispInfoDelegatesToPublicIPService() {
        let publicIPService = MockPublicIPService()
        let vm = makeVM(publicIPService: publicIPService)
        #expect(vm.ispInfo == nil)

        publicIPService.ispInfo = ISPInfo(publicIP: "1.2.3.4")
        #expect(vm.ispInfo?.publicIP == "1.2.3.4")
    }

    @Test func discoveredDevicesDelegatesToDiscoveryService() {
        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(deviceDiscovery: discovery)
        #expect(vm.discoveredDevices.isEmpty)
        #expect(vm.deviceCount == 0)
    }

    @Test func isScanningDelegatesToDiscoveryService() {
        let discovery = MockDeviceDiscoveryService()
        discovery.isScanning = false
        let vm = makeVM(deviceDiscovery: discovery)
        #expect(vm.isScanning == false)

        discovery.isScanning = true
        #expect(vm.isScanning == true)
    }

    @Test(arguments: [false, true])
    func iPadSidebarRowDoesNotObserveTheDeviceList(addDevice: Bool) throws {
        let discovery = SidebarDiscoveryFixture()
        let vm = makeVM(deviceDiscovery: discovery)
        let rowChanged = OSAllocatedUnfairLock(initialState: false)
        let countChanged = OSAllocatedUnfairLock(initialState: false)
        discovery.discoveredDevices = [DiscoveredDevice(ipAddress: "192.0.2.20", latency: 1, discoveredAt: .distantPast)]
        try #require(vm.deviceCount == 1)
        withObservationTracking {
            _ = ContentView.iPadNetworkStatusRow(dashboardVM: vm, accent: .blue)
        } onChange: { rowChanged.withLock { $0 = true } }
        withObservationTracking { _ = vm.deviceCount } onChange: { countChanged.withLock { $0 = true } }

        let device = DiscoveredDevice(ipAddress: "192.0.2.20", latency: 2, discoveredAt: .distantPast)
        let second = DiscoveredDevice(ipAddress: "192.0.2.21", latency: 3, discoveredAt: .distantPast)
        discovery.discoveredDevices = addDevice ? [device, second] : [device]
        #expect(countChanged.withLock { $0 })
        #expect(vm.deviceCount == (addDevice ? 2 : 1))
        #expect(!rowChanged.withLock { $0 }, "Only the count badge needs to observe the device list")
    }

    @Test func needsLocationPermissionWhenNotAuthorized() {
        let wifiService = MockWiFiInfoService()
        wifiService.isLocationAuthorized = false
        let vm = makeVM(wifiService: wifiService)
        #expect(vm.needsLocationPermission == true)
    }

    @Test func doesNotNeedLocationPermissionWhenAuthorized() {
        let wifiService = MockWiFiInfoService()
        wifiService.isLocationAuthorized = true
        let vm = makeVM(wifiService: wifiService)
        #expect(vm.needsLocationPermission == false)
    }

    @Test func sessionStartTimeIsSetOnInit() {
        let before = Date()
        let vm = makeVM()
        let after = Date()
        #expect(vm.sessionStartTime >= before)
        #expect(vm.sessionStartTime <= after)
    }

    @Test func sessionDurationFormatsMinutesOnly() {
        let vm = makeVM()
        // sessionStartTime was just set, so duration should be "0m"
        let duration = vm.sessionDuration
        #expect(duration.hasSuffix("m"))
    }

    @Test func refreshCallsWiFiServiceRefresh() async {
        let wifiService = MockWiFiInfoService()
        let vm = makeVM(wifiService: wifiService)
        await vm.refresh()
        #expect(wifiService.refreshCallCount == 1)
    }

    @Test func refreshCallsGatewayDetect() async {
        let gatewayService = MockGatewayService()
        let vm = makeVM(gatewayService: gatewayService)
        await vm.refresh()
        #expect(gatewayService.detectCallCount == 1)
    }

    @Test func selectNetworkSwitchesProfileAndScansWithProfileContext() async {
        let defaults = makeUserDefaults()
        let manager = NetworkProfileManager(
            userDefaults: defaults,
            activeProfilesProvider: { [] }
        )
        let profile = manager.addProfile(gateway: "10.20.30.1", subnet: "10.20.30.0/24", name: "Lab")
        #expect(profile != nil)
        guard let profile else { return }

        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(
            deviceDiscovery: discovery,
            networkProfileManager: manager,
            userDefaults: defaults
        )

        let switched = await vm.selectNetwork(id: profile.id)
        #expect(switched == true)
        #expect(vm.selectedNetworkID == profile.id)
        #expect(discovery.scanCallCount == 1)
        #expect(discovery.lastScannedProfile?.id == profile.id)
    }

    /// #1112: the Map saved another network as selected, which can be the only one saved.
    @Test(arguments: [true, false])
    func describesTheDevicesNetworkNotTheMapsSelection(ownNetworkSaved: Bool) throws {
        let network = NetworkUtilities.IPv4Network(
            networkAddress: 0xCB00_7100, broadcastAddress: 0xCB00_71FF, interfaceAddress: 0xCB00_7114, netmask: 0xFFFF_FF00
        )
        let own = NetworkProfile(interfaceName: "en0", ipAddress: "203.0.113.20", network: network, connectionType: .wifi)
        let defaults = makeUserDefaults()
        if ownNetworkSaved { _ = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [own] }) }
        let office = try selectOffice(in: defaults)
        let gateway = MockGatewayService()
        gateway.gateway = GatewayInfo(ipAddress: "203.0.113.254", latency: 2)
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [own] })
        let ownID = manager.localProfile?.id
        let scans = MockDeviceDiscoveryService()
        let vm = makeVM(gatewayService: gateway, deviceDiscovery: scans, networkProfileManager: manager, userDefaults: defaults)
        #expect(vm.activeNetwork?.displayName == "Wi-Fi — 203.0.113.0/24")
        #expect(vm.networkName == "Wi-Fi — 203.0.113.0/24", "The iPad sidebar, without a Wi-Fi name")
        #expect(vm.gateway?.ipAddress == "203.0.113.254")
        #expect(vm.deviceNetworkID == ownID)
        scans.discoveredDevices = [office, ownID].map { .init(ipAddress: "192.168.1.9", latency: 1, discoveredAt: .now, networkProfileID: $0) }
        #expect(vm.discoveredDevices.map(\.networkProfileID) == [ownID], "The list leaves out the devices the Map found")
        #expect(defaults.string(forKey: AppSettings.Keys.selectedNetworkProfileID) == office.uuidString, "The Map keeps its selection")
    }

    @Test func offlineWithOnlyAnotherNetworkSavedNamesNone() throws {
        let defaults = makeUserDefaults()
        _ = try selectOffice(in: defaults)
        #expect(makeVM(userDefaults: defaults).activeNetwork == nil)
    }

    /// What adding a network on the Map leaves in the settings.
    private func selectOffice(in defaults: UserDefaults) throws -> UUID {
        let map = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] })
        let office = try #require(map.addProfile(gateway: "198.51.100.1", subnet: "198.51.100.0/24", name: "Example Office"))
        defaults.set(office.id.uuidString, forKey: AppSettings.Keys.selectedNetworkProfileID)
        return office.id
    }

    @Test func addNetworkProfileRejectsUnreachableGateway() async {
        let pingService = MockPingService()
        pingService.mockResults = [
            PingResult(sequence: 1, host: "10.0.0.1", ttl: 64, time: 0, isTimeout: true)
        ]

        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(deviceDiscovery: discovery, pingService: pingService)

        let error = await vm.addNetworkProfile(
            gateway: "10.0.0.1",
            subnet: "10.0.0.0/24",
            name: "Unreachable"
        )

        #expect(error != nil)
        #expect(discovery.scanCallCount == 0)
    }

    @Test func addNetworkProfileAddsProfileAndScansWhenGatewayReachable() async {
        let defaults = makeUserDefaults()
        let manager = NetworkProfileManager(
            userDefaults: defaults,
            activeProfilesProvider: { [] }
        )

        let pingService = MockPingService()
        pingService.mockResults = [
            PingResult(sequence: 1, host: "10.0.0.1", ttl: 64, time: 1.2, isTimeout: false)
        ]

        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(
            deviceDiscovery: discovery,
            pingService: pingService,
            networkProfileManager: manager,
            userDefaults: defaults
        )

        let error = await vm.addNetworkProfile(
            gateway: "10.0.0.1",
            subnet: "10.0.0.0/24",
            name: "Office LAN"
        )

        #expect(error == nil)
        #expect(discovery.scanCallCount == 1)
        #expect(discovery.lastScannedProfile?.gatewayIP == "10.0.0.1")
        #expect(vm.selectedNetworkID == discovery.lastScannedProfile?.id)
    }

    // MARK: - Tests for commit 0dbdb85 (real dashboard data)

    @Test func systemDNSStartsAsDetecting() {
        let vm = makeVM()
        #expect(vm.systemDNS == "Detecting...")
    }

    @Test func anchorLatenciesEmptyBeforeRefresh() {
        let vm = makeVM()
        #expect(vm.anchorLatencies.isEmpty)
    }

    @Test func anchorLatenciesPopulatedAfterRefresh() async throws {
        let ping = MockPingService()
        ping.mockResults = [
            PingResult(sequence: 1, host: "8.8.8.8", ttl: 64, time: 15.0, isTimeout: false)
        ]
        let vm = makeVM(pingService: ping)
        await vm.refresh()
        await waitUntil { !vm.anchorLatencies.isEmpty }
        #expect(!vm.anchorLatencies.isEmpty)
    }

    @Test func latencyHistoryFromGatewayService() {
        let gateway = MockGatewayService()
        let vm = makeVM(gatewayService: gateway)
        #expect(vm.latencyHistory.isEmpty)

        gateway.latencyHistory = [12.0, 14.5, 11.2]
        #expect(vm.latencyHistory == [12.0, 14.5, 11.2])
    }

    @Test func recentEventsReflectsToolActivityLog() {
        ToolActivityLog.shared.clear()
        defer { ToolActivityLog.shared.clear() }

        ToolActivityLog.shared.add(tool: "Ping", target: "8.8.8.8", result: "1ms", success: true)
        ToolActivityLog.shared.add(tool: "Traceroute", target: "1.1.1.1", result: "3 hops", success: true)
        ToolActivityLog.shared.add(tool: "DNS", target: "google.com", result: "A: 1.2.3.4", success: true)
        ToolActivityLog.shared.add(tool: "Port Scan", target: "192.168.1.1", result: "Open: 80", success: true)

        let vm = makeVM()
        #expect(vm.recentEvents.count == 3) // prefix(3) caps the result
    }

    @Test func theSidebarShowsAGatewayTimeOnlyWhileTheDashboardIsOnScreen() async {
        let service = MockGatewayService()
        let defaults = makeUserDefaults()
        defaults.set(0, forKey: AppSettings.Keys.autoRefreshInterval) // Manual, like the card
        let vm = makeVM(gatewayService: service, userDefaults: defaults)
        await vm.refresh()
        vm.isDashboardOnScreen = true
        #expect(vm.sidebarGatewayText == nil)
        service.gateway = GatewayInfo(ipAddress: "192.0.2.1", latency: 4.6)
        #expect(vm.sidebarGatewayText == "5ms")
        vm.isDashboardOnScreen = false
        #expect(vm.sidebarGatewayText == "—")
        service.gateway = nil
        #expect(vm.sidebarGatewayText == nil)
    }

    /// #1136: a guess's reply says nothing about the router. A routed gateway that doesn't answer still does.
    @Test(arguments: [
        (nil, nil, nil, nil),
        (GatewayInfo(ipAddress: "192.0.2.1", latency: 4), 4, true, "Gateway 4ms"),
        (GatewayInfo(ipAddress: "192.0.2.1"), nil, false, nil),
        (GatewayInfo(ipAddress: "192.0.2.1", latency: 4, isAssumed: true), nil, nil, "Gateway —"),
        (GatewayInfo(ipAddress: "192.0.2.1", isAssumed: true), nil, nil, nil),
        (GatewayInfo(ipAddress: "192.0.2.1", latency: 4.6), 4.6, true, "Gateway 5ms"),
        (GatewayInfo(ipAddress: "192.0.2.1", latency: 4.5), 4.5, true, "Gateway 4ms")
    ] as [(GatewayInfo?, Double?, Bool?, String?)])
    func aGuessedGatewayIsMarkedOrLeftOut(gateway: GatewayInfo?, sidebar: Double?, reachable: Bool?, card: String?) {
        let service = MockGatewayService()
        service.gateway = gateway
        let vm = makeVM(gatewayService: service)

        #expect(vm.gatewayLatency == sidebar)
        #expect(vm.checklistGatewayReachable == reachable)
        #expect(vm.healthGatewayText == card)
    }

}

@MainActor
@Observable
private final class SidebarDiscoveryFixture: DeviceDiscoveryServiceProtocol {
    var discoveredDevices: [DiscoveredDevice] = []
    let isScanning = true
    let scanProgress = 0.5
    let scanPhase: ScanDisplayPhase = .arpScan
    let lastScanDate: Date? = nil

    func cachedDevices(for profile: NetworkProfile?) -> [DiscoveredDevice] { [] }
    func scanNetwork(subnet: String?) async {}
    func scanNetwork(profile: NetworkProfile?) async {}
    func stopScan() {}
}

// MARK: - Event Logging Dedup Tests

@Suite(.serialized)
@MainActor
struct DashboardViewModelEventLoggingTests {

    func makeVM(
        wifiService: MockWiFiInfoService = MockWiFiInfoService(),
        gatewayService: MockGatewayService = MockGatewayService(),
        pingService: any PingServiceProtocol = MockPingService(),
        activityLog: ToolActivityLog = .shared
    ) -> DashboardViewModel {
        let suiteName = "EventLoggingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] })
        return DashboardViewModel(
            networkMonitor: MockNetworkMonitorService(),
            wifiService: wifiService,
            gatewayService: gatewayService,
            publicIPService: MockPublicIPService(),
            deviceDiscoveryService: MockDeviceDiscoveryService(),
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: manager,
            pingService: pingService,
            activityLog: activityLog,
            userDefaults: defaults
        )
    }

    // MARK: WiFi Dedup

    @Test func wifiLogsOnFirstSSID() async {
        ToolActivityLog.shared.clear()
        defer { ToolActivityLog.shared.clear() }

        let wifiService = MockWiFiInfoService()
        wifiService.currentWiFi = WiFiInfo(ssid: "Home")
        let vm = makeVM(wifiService: wifiService)

        await vm.refresh()

        let wifiEvents = ToolActivityLog.shared.entries.filter { $0.tool == "WiFi" }
        #expect(wifiEvents.count == 1)
    }

    @Test func wifiDoesNotLogOnSameSSID() async {
        ToolActivityLog.shared.clear()
        defer { ToolActivityLog.shared.clear() }

        let wifiService = MockWiFiInfoService()
        wifiService.currentWiFi = WiFiInfo(ssid: "Home")
        let vm = makeVM(wifiService: wifiService)

        await vm.refresh()
        await vm.refresh()

        let wifiEvents = ToolActivityLog.shared.entries.filter { $0.tool == "WiFi" }
        #expect(wifiEvents.count == 1)
    }

    @Test func wifiLogsOnSSIDChange() async {
        ToolActivityLog.shared.clear()
        defer { ToolActivityLog.shared.clear() }

        let wifiService = MockWiFiInfoService()
        wifiService.currentWiFi = WiFiInfo(ssid: "Home")
        let vm = makeVM(wifiService: wifiService)

        await vm.refresh()

        wifiService.currentWiFi = WiFiInfo(ssid: "Office")
        await vm.refresh()

        let wifiEvents = ToolActivityLog.shared.entries.filter { $0.tool == "WiFi" }
        #expect(wifiEvents.count == 2)
    }

    // MARK: Gateway Dedup

    @Test func gatewayLogsOnFirstDetection() async {
        ToolActivityLog.shared.clear()
        defer { ToolActivityLog.shared.clear() }

        let gatewayService = MockGatewayService()
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 30.0)
        let vm = makeVM(gatewayService: gatewayService)

        await vm.refresh()

        let gatewayEvents = ToolActivityLog.shared.entries.filter { $0.tool == "Gateway" }
        #expect(gatewayEvents.count == 1)
    }

    @Test func gatewayDoesNotLogOnSmallDelta() async {
        ToolActivityLog.shared.clear()
        defer { ToolActivityLog.shared.clear() }

        let gatewayService = MockGatewayService()
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 30.0)
        let vm = makeVM(gatewayService: gatewayService)

        await vm.refresh() // first: latency=30ms, logs (first detection)

        // 35ms: delta = |35-30|/30 ≈ 16.7% < 30%, no threshold crossing — should NOT log
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 35.0)
        await vm.refresh()

        let gatewayEvents = ToolActivityLog.shared.entries.filter { $0.tool == "Gateway" }
        #expect(gatewayEvents.count == 1)
    }

    @Test func gatewayLogsOnLargeLatencyDelta() async {
        ToolActivityLog.shared.clear()
        defer { ToolActivityLog.shared.clear() }

        let gatewayService = MockGatewayService()
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 30.0)
        let vm = makeVM(gatewayService: gatewayService)

        await vm.refresh() // first: latency=30ms, logs

        // 45ms: delta = |45-30|/30 = 50% > 30%, both below 50ms — logs due to large delta
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 45.0)
        await vm.refresh()

        let gatewayEvents = ToolActivityLog.shared.entries.filter { $0.tool == "Gateway" }
        #expect(gatewayEvents.count == 2)
    }

    @Test func gatewayLogsOnThresholdCrossing() async {
        ToolActivityLog.shared.clear()
        defer { ToolActivityLog.shared.clear() }

        let gatewayService = MockGatewayService()
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 48.0)
        let vm = makeVM(gatewayService: gatewayService)

        await vm.refresh() // first: latency=48ms, logs

        // 52ms: delta = |52-48|/48 ≈ 8.3% < 30%, but crosses 50ms boundary — logs due to threshold
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 52.0)
        await vm.refresh()

        let gatewayEvents = ToolActivityLog.shared.entries.filter { $0.tool == "Gateway" }
        #expect(gatewayEvents.count == 2)
    }

    /// #918: a guessed address is said to be one, whether or not it replied.
    @Test(arguments: [
        (GatewayInfo(ipAddress: "192.0.2.1", latency: 4), "4ms", true),
        (GatewayInfo(ipAddress: "192.0.2.1"), "timeout", false),
        (GatewayInfo(ipAddress: "192.0.2.1", latency: 4, isAssumed: true), "— (guessed gateway)", true),
        (GatewayInfo(ipAddress: "192.0.2.1", isAssumed: true), "timeout (guessed gateway)", false)
    ])
    func gatewayEntrySaysWhenTheAddressIsGuessed(gateway: GatewayInfo, logged: String, success: Bool) async {
        let gatewayService = MockGatewayService()
        gatewayService.gateway = gateway
        let log = ToolActivityLog()
        await makeVM(gatewayService: gatewayService, activityLog: log).refresh()

        let entries = log.entries.filter { $0.tool == "Gateway" }
        #expect(entries.map(\.result) == [logged])
        #expect(entries.map(\.success) == [success])
    }

    // MARK: Anchor Summary

    @Test func anchorSummaryLoggedAfterRefresh() async throws {
        ToolActivityLog.shared.clear()
        defer { ToolActivityLog.shared.clear() }

        let ping = MockPingService()
        ping.mockResults = [
            PingResult(sequence: 1, host: "8.8.8.8", ttl: 64, time: 15.0, isTimeout: false)
        ]
        let vm = makeVM(pingService: ping)

        await vm.refresh()
        await waitUntil { !vm.anchorLatencies.isEmpty }

        let anchorEvents = ToolActivityLog.shared.entries.filter {
            $0.tool == "Internet" && $0.target == "Anchors"
        }
        #expect(!anchorEvents.isEmpty)
    }

    @Test func measureAnchorsPingsConcurrently() async {
        // Tracks in-flight ping calls so the test can verify parallel execution.
        // Three anchors pinged sequentially would peak at 1 in-flight; parallel via
        // TaskGroup peaks at 3.
        let ping = ConcurrencyTrackingPingService(delay: .milliseconds(100))
        let vm = makeVM(pingService: ping)

        await vm.refresh()
        await waitUntil { vm.anchorLatencies.count == 3 }

        #expect(vm.anchorLatencies.count == 3)
        #expect(ping.maxInFlight >= 2, "expected concurrent ping calls, got max=\(ping.maxInFlight)")
    }

    @Test func measureAnchorsRecordsAllSuccessfulAnchors() async {
        let ping = ConcurrencyTrackingPingService(delay: .milliseconds(10))
        let vm = makeVM(pingService: ping)

        await vm.refresh()
        await waitUntil { vm.anchorLatencies.count == 3 }

        #expect(Set(vm.anchorLatencies.keys) == ["Google", "Cloudflare", "Apple"])
        for value in vm.anchorLatencies.values {
            #expect(value == 10.0)
        }
    }

    // MARK: - Anchor resilience (#319)

    @Test func measureAnchorsMapsDistinctLatenciesToCorrectAnchor() async {
        let ping = ScriptedPingService()
        ping.script(host: "8.8.8.8", results: [
            PingResult(sequence: 1, host: "8.8.8.8", ttl: 64, time: 12.0, isTimeout: false)
        ])
        ping.script(host: "1.1.1.1", results: [
            PingResult(sequence: 1, host: "1.1.1.1", ttl: 64, time: 30.0, isTimeout: false)
        ])
        ping.script(host: "17.253.144.10", results: [
            PingResult(sequence: 1, host: "17.253.144.10", ttl: 64, time: 20.0, isTimeout: false)
        ])

        let vm = makeVM(pingService: ping)
        await vm.refresh()
        await waitUntil { vm.anchorLatencies.count == 3 }

        #expect(vm.anchorLatencies["Google"] == 12.0)
        #expect(vm.anchorLatencies["Cloudflare"] == 30.0)
        #expect(vm.anchorLatencies["Apple"] == 20.0)
    }

    @Test func oneAnchorTimingOutTwiceLeavesOthersPresent() async {
        let ping = ScriptedPingService()
        ping.script(host: "8.8.8.8", results: [
            PingResult(sequence: 1, host: "8.8.8.8", ttl: 64, time: 12.0, isTimeout: false)
        ])
        ping.script(host: "1.1.1.1", results: [
            PingResult(sequence: 1, host: "1.1.1.1", ttl: 64, time: 30.0, isTimeout: false)
        ])
        // Apple anchor times out on both attempts (initial + retry).
        ping.script(host: "17.253.144.10", results: [
            PingResult(sequence: 1, host: "17.253.144.10", ttl: 0, time: 0, isTimeout: true)
        ])
        ping.script(host: "17.253.144.10", results: [
            PingResult(sequence: 1, host: "17.253.144.10", ttl: 0, time: 0, isTimeout: true)
        ])

        let vm = makeVM(pingService: ping)
        await vm.refresh()
        await waitUntil { vm.anchorLatencies.count == 2 }

        #expect(vm.anchorLatencies["Google"] == 12.0)
        #expect(vm.anchorLatencies["Cloudflare"] == 30.0)
        #expect(vm.anchorLatencies["Apple"] == nil)
        #expect(ping.callCount(for: "17.253.144.10") == 2)
    }

    @Test func retriesAnchorOnceBeforeGivingUp() async {
        let ping = ScriptedPingService()
        // First attempt times out, second succeeds.
        ping.script(host: "8.8.8.8", results: [
            PingResult(sequence: 1, host: "8.8.8.8", ttl: 0, time: 0, isTimeout: true)
        ])
        ping.script(host: "8.8.8.8", results: [
            PingResult(sequence: 1, host: "8.8.8.8", ttl: 64, time: 14.0, isTimeout: false)
        ])
        ping.script(host: "1.1.1.1", results: [
            PingResult(sequence: 1, host: "1.1.1.1", ttl: 64, time: 30.0, isTimeout: false)
        ])
        ping.script(host: "17.253.144.10", results: [
            PingResult(sequence: 1, host: "17.253.144.10", ttl: 64, time: 20.0, isTimeout: false)
        ])

        let vm = makeVM(pingService: ping)
        await vm.refresh()
        await waitUntil { vm.anchorLatencies["Google"] == 14.0 }

        #expect(ping.callCount(for: "8.8.8.8") == 2)
    }

    @Test func keepsLastGoodValueWhenAnchorLaterTimesOut() async {
        let ping = ScriptedPingService()
        ping.script(host: "8.8.8.8", results: [
            PingResult(sequence: 1, host: "8.8.8.8", ttl: 64, time: 12.0, isTimeout: false)
        ])
        ping.script(host: "1.1.1.1", results: [
            PingResult(sequence: 1, host: "1.1.1.1", ttl: 64, time: 30.0, isTimeout: false)
        ])
        ping.script(host: "17.253.144.10", results: [
            PingResult(sequence: 1, host: "17.253.144.10", ttl: 64, time: 20.0, isTimeout: false)
        ])

        let vm = makeVM(pingService: ping)
        await vm.refresh()
        await waitUntil { vm.anchorLatencies.count == 3 }
        #expect(vm.anchorLatencies["Google"] == 12.0)

        // Second round: Google times out on both attempts; the others succeed with new values.
        ping.script(host: "8.8.8.8", results: [
            PingResult(sequence: 1, host: "8.8.8.8", ttl: 0, time: 0, isTimeout: true)
        ])
        ping.script(host: "8.8.8.8", results: [
            PingResult(sequence: 1, host: "8.8.8.8", ttl: 0, time: 0, isTimeout: true)
        ])
        ping.script(host: "1.1.1.1", results: [
            PingResult(sequence: 1, host: "1.1.1.1", ttl: 64, time: 31.0, isTimeout: false)
        ])
        ping.script(host: "17.253.144.10", results: [
            PingResult(sequence: 1, host: "17.253.144.10", ttl: 64, time: 21.0, isTimeout: false)
        ])

        await vm.refresh()
        await waitUntil { vm.anchorLatencies["Cloudflare"] == 31.0 }

        // Google's prior good value must survive the timed-out round, not be blanked to nil.
        #expect(vm.anchorLatencies["Google"] == 12.0)
    }
}

// MARK: - Concurrency Tracking Mock

/// Mock ping service that records the peak number of in-flight ping calls.
/// Used to assert that `DashboardViewModel.measureAnchors` runs anchors in parallel
/// rather than sequentially.
final class ConcurrencyTrackingPingService: PingServiceProtocol, Sendable {
    private struct State {
        var inFlight = 0
        var maxInFlight = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let delay: Duration

    init(delay: Duration = .milliseconds(50)) {
        self.delay = delay
    }

    var maxInFlight: Int {
        state.withLock { $0.maxInFlight }
    }

    func ping(host: String, count: Int, timeout: TimeInterval) async -> AsyncStream<PingResult> {
        state.withLock {
            $0.inFlight += 1
            $0.maxInFlight = max($0.maxInFlight, $0.inFlight)
        }

        try? await Task.sleep(for: delay)

        state.withLock { $0.inFlight -= 1 }

        let result = PingResult(sequence: 1, host: host, ttl: 64, time: 10.0, isTimeout: false)
        return AsyncStream { continuation in
            continuation.yield(result)
            continuation.finish()
        }
    }

    func stop() async {}

    func calculateStatistics(_ results: [PingResult], requestedCount: Int?) async -> PingStatistics? {
        nil
    }
}

// MARK: - Scripted Per-Host Mock

/// Mock ping service whose results are scripted per host, per call. Each call to
/// `ping(host:...)` consumes the next queued script for that host (repeating the
/// last queued script once exhausted), so tests can simulate one anchor timing out
/// while others succeed, and verify retry behaviour independently per host.
final class ScriptedPingService: PingServiceProtocol, Sendable {
    private struct State {
        var scripts: [String: [[PingResult]]] = [:]
        var callCounts: [String: Int] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Queues `results` to be returned by the next call to `ping(host:)` for `host`.
    func script(host: String, results: [PingResult]) {
        state.withLock { $0.scripts[host, default: []].append(results) }
    }

    func callCount(for host: String) -> Int {
        state.withLock { $0.callCounts[host, default: 0] }
    }

    func ping(host: String, count: Int, timeout: TimeInterval) async -> AsyncStream<PingResult> {
        let results = state.withLock { state -> [PingResult] in
            let index = state.callCounts[host, default: 0]
            state.callCounts[host, default: 0] += 1
            guard let scripts = state.scripts[host], !scripts.isEmpty else { return [] }
            return scripts[min(index, scripts.count - 1)]
        }
        return AsyncStream { continuation in
            for result in results { continuation.yield(result) }
            continuation.finish()
        }
    }

    func stop() async {}

    func calculateStatistics(_ results: [PingResult], requestedCount: Int?) async -> PingStatistics? {
        nil
    }
}
