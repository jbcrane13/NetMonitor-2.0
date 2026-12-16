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
            userDefaults: defaults,
            joinClock: join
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

    @Test func noGatewayOnlyAfterARefreshFoundNone() async {
        let vm = makeVM()
        // Launch: no refresh has finished, so a missing gateway is not yet a failure.
        #expect(vm.monitoringBadge == .live)
        await vm.refresh()
        #expect(vm.monitoringBadge == .noGateway)
    }

    @Test func liveAgainOnceARefreshFindsTheGateway() async {
        let vm = makeVM()
        await vm.refresh()
        #expect(vm.monitoringBadge == .noGateway)
        gateway.gateway = GatewayInfo(ipAddress: "192.168.1.1")
        await vm.refresh()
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
        await vm.refresh()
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
        #expect(vm.monitoringBadge == .noGateway)
    }

    @Test func aJoinDuringDetectionIsFollowedByAnotherLook() async {
        let vm = makeVM()
        gateway.onDetect = { [join] in join.noteResume() }
        await vm.refresh()
        gateway.onDetect = nil
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        #expect(vm.monitoringBadge == .noGateway)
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
        #expect(vm.monitoringBadge == .noGateway)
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
        while publicIP.fetchCallCount == 0 {
            await Task.yield()
        }
        gateway.onDetect = nil

        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 1)

        release.finish()
        await refresh.value
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        #expect(vm.monitoringBadge == .noGateway)
    }

    /// The same when a join drops a finished gateway result while the refresh is still running.
    @Test func aJoinAfterDetectionInARunningRefreshIsFollowedByAnotherLook() async {
        let vm = makeVM()
        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        let refresh = Task { await vm.refresh() }
        while publicIP.fetchCallCount == 0 {
            await Task.yield()
        }
        join.noteResume()

        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 1)

        release.finish()
        await refresh.value
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        #expect(vm.monitoringBadge == .noGateway)
    }

    /// And for a path change: the launch refresh has its gateway result and is waiting for the
    /// public IP when the path monitor's first report lands.
    @Test func aPathChangeInARunningRefreshIsFollowedByAnotherLook() async {
        monitor.isConnected = false
        let vm = makeVM()
        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        let refresh = Task { await vm.refresh() }
        while publicIP.fetchCallCount == 0 {
            await Task.yield()
        }
        monitor.isConnected = true

        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 1)

        release.finish()
        await refresh.value
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        #expect(vm.monitoringBadge == .noGateway)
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
        #expect(vm.monitoringBadge == .noGateway)
    }

    private let routerAddress = "192.168.1.1"

    private func answeringPing() -> MockPingService {
        let ping = MockPingService()
        ping.mockResults = [PingResult(sequence: 1, host: routerAddress, ttl: 64, time: 10.0, isTimeout: false)]
        return ping
    }

    /// The real gateway service over a mock ping.
    private func gatewayService(_ ping: MockPingService, route: NetworkUtilities.DefaultRouteLookup) -> GatewayService {
        GatewayService(pingService: ping, routeLookup: { route }, subnetGuess: { [routerAddress] in routerAddress })
    }

    /// Leaving Home cancels the refresh under way. Its ping stream ends without a reply, which
    /// says nothing about the router.
    @Test func aCancelledProbeIsNotAGatewayThatStoppedAnswering() async {
        let ping = answeringPing()
        let vm = makeVM(gatewayService: gatewayService(ping, route: .gateway(routerAddress)))
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)

        ping.holdsStreamOpen = true
        let refresh = Task { await vm.refresh() }
        #expect(await received(2, from: ping.probeStarts.stream))
        refresh.cancel()
        await refresh.value
        #expect(vm.monitoringBadge == .live)

        // The look that was cut short is still owed.
        ping.holdsStreamOpen = false
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 3)
    }

    /// A router in the routing table that ignores pings is there.
    @Test func aRoutedGatewayThatIgnoresPingsIsNotAFailure() async {
        let vm = makeVM(gatewayService: gatewayService(MockPingService(), route: .gateway(routerAddress)))
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    // MARK: - Lead review round 4 on PR #738

    /// The table was read and has no default route. A device answering at the subnet's first
    /// address does not make one.
    @Test func aNetworkWithNoDefaultRouteHasNoGatewayEvenIfItsFirstHostAnswers() async {
        let vm = makeVM(gatewayService: gatewayService(answeringPing(), route: .noDefaultRoute))
        await vm.refresh()
        #expect(vm.monitoringBadge == .noGateway)
    }

    /// The table could not be read. A silent first host is no evidence that the router is gone.
    @Test func aGuessedAddressThatIsSilentIsNotAFailure() async {
        let vm = makeVM(gatewayService: gatewayService(MockPingService(), route: .unavailable))
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    /// Nor is a guessed address that answered and then stopped: it may never have been the router.
    @Test func aGuessedAddressThatStopsAnsweringIsNotAFailure() async {
        let ping = answeringPing()
        let vm = makeVM(gatewayService: gatewayService(ping, route: .unavailable))
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)

        ping.mockResults = []
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    /// A probe finishes and the router answers; then the path monitor's first report changes
    /// the path without a join. On the new path a router at the same address ignores pings: the
    /// answer on the other path is not its history.
    @Test func anAnswerOnAnotherPathIsNotHistoryForThisOne() async {
        monitor.connectionType = .ethernet
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: 5)
        let vm = makeVM()
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)

        monitor.connectionType = .wifi
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: nil)
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        #expect(vm.monitoringBadge == .live)
    }

    /// A guess claims nothing, but it was still made on one network: after a join the loop
    /// looks again at once, as it does for any other result.
    @Test func aJoinAfterAGuessIsFollowedByAnotherLook() async {
        let ping = MockPingService()
        let vm = makeVM(gatewayService: gatewayService(ping, route: .unavailable))
        await vm.refresh()
        #expect(ping.pingCallCount == 1)

        join.noteResume()
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 2)
    }

    /// So too after a path change that is not a join.
    @Test func aPathChangeAfterAGuessIsFollowedByAnotherLook() async {
        monitor.connectionType = .ethernet
        let ping = MockPingService()
        let vm = makeVM(gatewayService: gatewayService(ping, route: .unavailable))
        await vm.refresh()
        #expect(ping.pingCallCount == 1)

        monitor.connectionType = .wifi
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 2)

        // Once looked at on this path, the loop goes back to waiting out the interval.
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 2)
    }
}
