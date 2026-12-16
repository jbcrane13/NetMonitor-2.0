import Testing
import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore

/// #722: the Home badge as the dashboard's view model derives it from the path, the Auto-Refresh
/// setting, the discovery service's scan and the last refresh's gateway result.
@Suite("Dashboard monitoring badge")
@MainActor
struct DashboardMonitoringBadgeTests {
    private let defaults: UserDefaults
    private let monitor = MockNetworkMonitorService()
    private let gateway = MockGatewayService()
    private let discovery = MockDeviceDiscoveryService()
    private let publicIP = MockPublicIPService()
    /// The network joins the app has seen; a test's `noteResume()` is a move to another network.
    private let join = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)

    init() throws {
        let suiteName = "DashboardMonitoringBadgeTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeVM(gatewayService: (any GatewayServiceProtocol)? = nil) -> DashboardViewModel {
        DashboardViewModel(
            networkMonitor: monitor,
            wifiService: MockWiFiInfoService(),
            gatewayService: gatewayService ?? gateway,
            publicIPService: publicIP,
            deviceDiscoveryService: discovery,
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            pingService: MockPingService(),
            activityLog: ToolActivityLog(),
            userDefaults: defaults,
            joinClock: join
        )
    }

    private let routerAddress = "192.168.1.1"

    /// The one failure the badge reports: a routed gateway that answered on this network and
    /// path, and then did not.
    private func routerGoesQuiet(_ vm: DashboardViewModel) async {
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: 2)
        await vm.refresh()
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: nil)
        await vm.refresh()
    }

    /// The last look was recorded for the network the phone is on: the next pass does not look again.
    private func expectNoFurtherLook(_ vm: DashboardViewModel) async {
        let looks = gateway.detectCallCount
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == looks)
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

    @Test func noGatewayOnlyAfterARouterThatAnsweredGoesQuiet() async {
        let vm = makeVM()
        #expect(vm.monitoringBadge == .live)
        await routerGoesQuiet(vm)
        #expect(vm.monitoringBadge == .noGateway)
    }

    @Test func liveAgainOnceTheRouterAnswers() async {
        let vm = makeVM()
        await routerGoesQuiet(vm)
        #expect(vm.monitoringBadge == .noGateway)
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: 3)
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    /// The routing table named no gateway and the phone has no IPv4 address to guess from, as
    /// on an IPv6-only network. Nothing is known, which is not a failure (round 5).
    @Test func anUnavailableLookupWithNoAddressIsNotAFailure() async {
        let vm = makeVM()
        await vm.refresh()
        #expect(gateway.detection == .unavailable(guess: nil))
        #expect(vm.monitoringBadge == .live)
    }

    /// A gateway that ignores pings is still a gateway: only a missing one is a failure.
    @Test func aGatewayThatDoesNotAnswerPingsIsNotAFailure() async {
        let vm = makeVM()
        gateway.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: nil)
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    /// A refresh that ran with no path found no gateway; that says nothing about the Wi-Fi the
    /// phone joined afterwards.
    @Test func aResultFromBeforeThePathChangedIsNotShown() async {
        let vm = makeVM()
        monitor.isConnected = false
        monitor.connectionType = .none
        await vm.refresh()
        #expect(vm.monitoringBadge == .offline)
        monitor.isConnected = true
        monitor.connectionType = .wifi
        #expect(vm.monitoringBadge == .live)
    }

    /// The gateway's address is still known (or guessed from the subnet) when the router is down,
    /// so a gateway that answered before and no longer does is a failure too.
    @Test func aGatewayThatStopsAnsweringIsAFailure() async {
        let vm = makeVM()
        gateway.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 2)
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
        gateway.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: nil)
        await vm.refresh()
        #expect(vm.monitoringBadge == .noGateway)
        gateway.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 3)
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    /// Another network's gateway that has never answered is not the one that stopped answering.
    @Test func aDifferentGatewayThatHasNeverAnsweredIsNotAFailure() async {
        let vm = makeVM()
        gateway.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 2)
        await vm.refresh()
        gateway.gateway = GatewayInfo(ipAddress: "10.0.0.1", latency: nil)
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    // MARK: - A result belongs to the network it was measured on (lead review, PR #738)

    /// Both networks are Wi-Fi, so the path's type says nothing: only the join does.
    @Test func aFailureOnOneWiFiIsNotShownOnTheNext() async {
        let vm = makeVM()
        await routerGoesQuiet(vm)
        #expect(vm.monitoringBadge == .noGateway)
        join.noteResume()
        #expect(vm.monitoringBadge == .live)
    }

    /// The phone moves while the gateway is being looked for: what comes back describes the old
    /// network, or a mix of the two.
    @Test func aDetectionThatSpansAJoinIsDropped() async {
        let vm = makeVM()
        gateway.onDetect = { [join] in join.noteResume() }
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    /// The new network's router has the old one's address and ignores pings: it never answered,
    /// so it has not stopped answering.
    @Test func anotherNetworksGatewayAtTheSameAddressHasNotStoppedAnswering() async {
        let vm = makeVM()
        gateway.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 2)
        await vm.refresh()
        join.noteResume()
        gateway.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: nil)
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    /// A join drops the result, so with automatic refresh on the loop looks again at once rather
    /// than leave the badge on LIVE until the interval is up.
    @Test func afterAJoinTheLoopLooksForTheGatewayAgain() async {
        let vm = makeVM()
        await vm.refresh()
        join.noteResume()
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        await expectNoFurtherLook(vm)
    }

    @Test func aJoinDuringDetectionIsFollowedByAnotherLook() async {
        let vm = makeVM()
        gateway.onDetect = { [join] in join.noteResume() }
        await vm.refresh()
        gateway.onDetect = nil
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        await expectNoFurtherLook(vm)
    }

    /// Manual means the app refreshes only when asked.
    @Test func inManualAJoinDoesNotRefresh() async {
        setAutoRefresh(0)
        let vm = makeVM()
        await vm.refresh()
        join.noteResume()
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 1)
        #expect(vm.monitoringBadge == .manual)
    }

    /// At launch the first refresh can finish before the path monitor's first report, which is
    /// not a join: the result is for a path that is no longer the one shown, so look again.
    @Test func afterThePathChangesTheLoopLooksForTheGatewayAgain() async {
        monitor.isConnected = false
        let vm = makeVM()
        await vm.refresh()
        monitor.isConnected = true
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        await expectNoFurtherLook(vm)
    }

    /// Lead review round 2 on PR #738: the phone changes network while a refresh is looking for
    /// the gateway, and that refresh is still waiting for the public IP at the loop's next pass.
    /// The pass can't refresh, so the look it owes must wait for the next one, not the interval.
    @Test func aLookOwedWhileARefreshIsRunningIsKeptForTheNextPass() async {
        let vm = makeVM()
        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        gateway.onDetect = { [join] in join.noteResume() }
        let refresh = Task { await vm.refresh() }
        await waitUntil { publicIP.fetchCallCount > 0 }
        #expect(publicIP.fetchCallCount == 1)
        gateway.onDetect = nil

        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 1)

        release.finish()
        await refresh.value
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        await expectNoFurtherLook(vm)
    }

    /// The same when a join drops a finished gateway result while the refresh is still running.
    @Test func aJoinAfterDetectionInARunningRefreshIsFollowedByAnotherLook() async {
        let vm = makeVM()
        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        let refresh = Task { await vm.refresh() }
        await waitUntil { publicIP.fetchCallCount > 0 }
        #expect(publicIP.fetchCallCount == 1)
        join.noteResume()

        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 1)

        release.finish()
        await refresh.value
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        await expectNoFurtherLook(vm)
    }

    /// And for a path change: the launch refresh has its gateway result and is waiting for the
    /// public IP when the path monitor's first report lands.
    @Test func aPathChangeInARunningRefreshIsFollowedByAnotherLook() async {
        monitor.isConnected = false
        let vm = makeVM()
        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        let refresh = Task { await vm.refresh() }
        await waitUntil { publicIP.fetchCallCount > 0 }
        #expect(publicIP.fetchCallCount == 1)
        monitor.isConnected = true

        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 1)

        release.finish()
        await refresh.value
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        await expectNoFurtherLook(vm)
    }

    // MARK: - Lead review round 3 on PR #738

    /// The path monitor's first report lands while the gateway is being looked for. It is not a
    /// join, so only the path says the result was measured somewhere else.
    @Test func aPathChangeDuringDetectionDropsTheResultAndLooksAgain() async {
        monitor.connectionType = .ethernet
        let vm = makeVM()
        gateway.onDetect = { [monitor] in monitor.connectionType = .wifi }
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)

        gateway.onDetect = nil
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        await expectNoFurtherLook(vm)
    }
}
