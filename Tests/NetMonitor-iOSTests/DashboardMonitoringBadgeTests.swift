import Testing
import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore

/// #722: the Home badge as the dashboard's view model derives it from the path, the Auto-Refresh
/// setting and the discovery service's scan.
@Suite("Dashboard monitoring badge")
@MainActor
struct DashboardMonitoringBadgeTests {
    private let defaults: UserDefaults
    private let monitor = MockNetworkMonitorService()
    private let gateway = MockGatewayService()
    private let discovery = MockDeviceDiscoveryService()

    init() throws {
        let suiteName = "DashboardMonitoringBadgeTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeVM() -> DashboardViewModel {
        DashboardViewModel(
            networkMonitor: monitor,
            wifiService: MockWiFiInfoService(),
            gatewayService: gateway,
            publicIPService: MockPublicIPService(),
            deviceDiscoveryService: discovery,
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            pingService: MockPingService(),
            userDefaults: defaults
        )
    }

    private func setAutoRefresh(_ seconds: Int) {
        defaults.set(seconds, forKey: AppSettings.Keys.autoRefreshInterval)
    }

    @Test func liveOnWiFiWithAutoRefreshOn() {
        #expect(makeVM().monitoringBadge == .live)
    }

    @Test func manualFromLaunchWhenAutoRefreshIsManual() {
        setAutoRefresh(0)
        #expect(makeVM().monitoringBadge == .manual)
    }

    /// Settings writes the interval while the dashboard is covered; the refresh on return picks it up.
    @Test func aRefreshPicksUpAutoRefreshSwitchedToManual() async {
        let vm = makeVM()
        gateway.gateway = GatewayInfo(ipAddress: "192.168.1.1")
        setAutoRefresh(0)
        await vm.refresh()
        #expect(vm.monitoringBadge == .manual)
    }

    /// The auto-refresh loop re-reads the setting through `syncMonitoringClock()` every few seconds.
    @Test func theMonitoringClockSyncPicksUpTheSettingBothWays() {
        let vm = makeVM()
        setAutoRefresh(0)
        vm.syncMonitoringClock()
        #expect(vm.monitoringBadge == .manual)
        setAutoRefresh(300)
        vm.syncMonitoringClock()
        #expect(vm.monitoringBadge == .live)
    }

    @Test func scanningWhileTheDiscoveryServiceScans() {
        let vm = makeVM()
        discovery.isScanning = true
        #expect(vm.monitoringBadge == .scanning)
        discovery.isScanning = false
        #expect(vm.monitoringBadge == .live)
    }

    @Test func cellularOnCellularOnly() {
        monitor.connectionType = .cellular
        #expect(makeVM().monitoringBadge == .cellular)
    }

    @Test func offlineWithNoPath() {
        monitor.isConnected = false
        monitor.connectionType = .none
        #expect(makeVM().monitoringBadge == .offline)
    }

    /// The badge does not report a failed refresh yet (follow-up to #722).
    @Test func aRefreshThatFindsNoGatewayLeavesTheBadgeLive() async {
        let vm = makeVM()
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }
}
