import Testing
import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore

/// #722: what the Home badge and the dashboard make of a gateway detection, by where the
/// address came from: the routing table, or a guess from the subnet when the table named none.
@Suite("Dashboard gateway provenance")
@MainActor
struct DashboardGatewayProvenanceTests {
    private let defaults: UserDefaults
    private let monitor = MockNetworkMonitorService()
    private let gateway = MockGatewayService()
    /// The network joins the app has seen; a test's `noteResume()` is a move to another network.
    private let join = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
    private let routerAddress = "192.168.1.1"
    private let publicIP = MockPublicIPService()
    /// The ping service the dashboard measures its internet anchors with.
    private let anchorPing = MockPingService()

    init() throws {
        let suiteName = "DashboardGatewayProvenanceTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeVM(gatewayService: (any GatewayServiceProtocol)? = nil) -> DashboardViewModel {
        DashboardViewModel(
            networkMonitor: monitor,
            wifiService: MockWiFiInfoService(),
            gatewayService: gatewayService ?? gateway,
            publicIPService: publicIP,
            deviceDiscoveryService: MockDeviceDiscoveryService(),
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            pingService: anchorPing,
            activityLog: ToolActivityLog(),
            userDefaults: defaults,
            joinClock: join,
            networkEvidence: { [addresses, route] in NetworkEvidence(addresses: addresses.value, routedGateway: route.value) }
        )
    }

    /// The last look was recorded for the network the phone is on: the next pass does not look again.
    private func expectNoFurtherLook(_ vm: DashboardViewModel) async {
        let looks = gateway.detectCallCount
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == looks)
    }

    private func answeringPing() -> MockPingService {
        let ping = MockPingService()
        ping.mockResults = [PingResult(sequence: 1, host: routerAddress, ttl: 64, time: 10.0, isTimeout: false)]
        return ping
    }

    /// The real gateway service over a mock ping. `routed` is what the routing table names;
    /// `guess` is the subnet's first host, nil when the phone has no IPv4 address.
    private func gatewayService(_ ping: MockPingService, routed: String?, guess: String? = "192.168.1.1") -> GatewayService {
        route.value = routed
        return GatewayService(
            pingService: ping, routedGateway: { [route] in route.value }, subnetGuess: { guess },
            addresses: { [addresses] in addresses.value }, joinClock: join
        )
    }

    /// The gateway the routing table names, which with the phone's addresses says which
    /// network it is on.
    private let route = Shifting<String?>(nil)

    // MARK: - The same addresses behind another router; Manual stays manual (reviews, round 7)

    /// In Manual, a move behind another router that hands out the same addresses shows none
    /// of the last network's measurements, and nothing looks by itself. The card says how to
    /// look, not that a scan is running.
    @Test func inManualTheSameAddressesBehindAnotherRouterShowNothingAndNothingScans() async {
        defaults.set(0, forKey: AppSettings.Keys.autoRefreshInterval)
        let ping = answeringPing()
        let vm = makeVM(gatewayService: gatewayService(ping, routed: routerAddress))
        await vm.refresh()
        #expect(vm.gatewayAddressText == routerAddress)

        route.value = "192.168.1.254"
        join.noteResume()
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 1)
        #expect(vm.gateway == nil)
        #expect(vm.gatewayLatency == nil)
        #expect(vm.routerReachable == nil)
        #expect(vm.latencyHistory.isEmpty)
        #expect(vm.gatewayAddressText == "Pull to refresh")
    }

    /// "Scanning…" is for a refresh that is running.
    @Test func theGatewayCardSaysScanningOnlyWhileARefreshRuns() async {
        defaults.set(0, forKey: AppSettings.Keys.autoRefreshInterval)
        let ping = answeringPing()
        ping.holdsStreamOpen = true
        let vm = makeVM(gatewayService: gatewayService(ping, routed: routerAddress))
        #expect(vm.gatewayAddressText == "Pull to refresh")

        let refresh = Task { await vm.refresh() }
        #expect(await received(1, from: ping.probeStarts.stream))
        #expect(vm.gatewayAddressText == "Scanning…")

        ping.finishHeldStreams()
        await refresh.value
        #expect(vm.gatewayAddressText == routerAddress)
    }

    /// A lookup that names no gateway leaves the card with nothing to show: once it is over,
    /// that is not a scan either, in Manual or with Auto-Refresh on.
    @Test(arguments: [0, 60])
    func aFinishedLookupWithNoGatewayIsNotAScan(interval: Int) async {
        defaults.set(interval, forKey: AppSettings.Keys.autoRefreshInterval)
        let vm = makeVM(gatewayService: gatewayService(MockPingService(), routed: nil, guess: nil))
        await vm.refresh()
        #expect(vm.gatewayAddressText == "Pull to refresh")
    }

    // MARK: - With Auto-Refresh on, a look that came to nothing is followed by another (round 8)

    /// The network comes to read differently under the same join and the service lets the
    /// result go. With Auto-Refresh on, the next pass looks again at once.
    @Test func inAutoAResultThatEndsUnderTheSameJoinIsFollowedByAnotherLook() async {
        defaults.set(60, forKey: AppSettings.Keys.autoRefreshInterval)
        let ping = answeringPing()
        let vm = makeVM(gatewayService: gatewayService(ping, routed: routerAddress))
        await vm.refresh()
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 1)

        route.value = "192.168.1.254"
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 2)
        #expect(vm.gateway?.ipAddress == "192.168.1.254")
    }

    /// A probe the service dropped, because the network read differently before it ended,
    /// leaves a look owed: the next pass makes it.
    @Test func inAutoADroppedProbeIsFollowedByAnotherLook() async {
        defaults.set(60, forKey: AppSettings.Keys.autoRefreshInterval)
        let ping = answeringPing()
        ping.holdsStreamOpen = true
        let vm = makeVM(gatewayService: gatewayService(ping, routed: routerAddress))
        let refresh = Task { await vm.refresh() }
        #expect(await received(1, from: ping.probeStarts.stream))
        route.value = "192.168.1.254"
        ping.finishHeldStreams()
        await refresh.value
        #expect(vm.gateway == nil)

        ping.holdsStreamOpen = false
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 2)
        #expect(vm.gateway?.ipAddress == "192.168.1.254")
    }

    // MARK: - Leaving Home during the launch refresh (adversarial review, round 7)

    /// Home goes away while the launch refresh is fetching the public IP: the anchors are not
    /// measured afterwards and the view is told Home has gone.
    @Test func leavingHomeDuringThePublicIPFetchStartsNoAnchorMeasurement() async {
        defaults.set(60, forKey: AppSettings.Keys.autoRefreshInterval)
        let vm = makeVM(gatewayService: gatewayService(answeringPing(), routed: routerAddress))
        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        let appear = Task { await vm.refreshThenStartAutoRefresh() }
        await waitUntil { publicIP.fetchCallCount == 1 }
        #expect(publicIP.fetchCallCount == 1)

        appear.cancel()
        vm.stopAutoRefresh()
        release.finish()
        #expect(await appear.value == false)
        await Task.yield()
        #expect(anchorPing.pingCallCount == 0)
        #expect(!vm.isAutoRefreshing)
    }

    /// Home disappears while its first refresh is still probing: the view stops the loop and
    /// its task is cancelled. When the probe returns, nothing starts the loop or the
    /// monitoring clock again behind the user's back.
    @Test func leavingHomeDuringTheLaunchRefreshStartsNothingOffscreen() async {
        defaults.set(60, forKey: AppSettings.Keys.autoRefreshInterval)
        let ping = answeringPing()
        ping.holdsStreamOpen = true
        let vm = makeVM(gatewayService: gatewayService(ping, routed: routerAddress))
        let appear = Task { await vm.refreshThenStartAutoRefresh() }
        #expect(await received(1, from: ping.probeStarts.stream))

        vm.stopAutoRefresh()
        appear.cancel()
        ping.finishHeldStreams()
        // The view starts its health refresh only when told Home is still on screen.
        #expect(await appear.value == false)
        #expect(!vm.isAutoRefreshing)
        #expect(!vm.isCountingMonitoringTime)
        #expect(ping.pingCallCount == 1)
        // Nor does the rest of the refresh go on behind the user's back.
        #expect(publicIP.fetchCallCount == 0)
        await Task.yield()
        #expect(anchorPing.pingCallCount == 0)

        // Back on Home: the loop and the clock start as usual.
        ping.holdsStreamOpen = false
        #expect(await vm.refreshThenStartAutoRefresh())
        #expect(publicIP.fetchCallCount == 1)
        #expect(vm.isAutoRefreshing)
        #expect(vm.isCountingMonitoringTime)
        vm.stopAutoRefresh()
    }

    /// The phone's addresses, which are all the service can read of which network it is on.
    private let addresses = Shifting<String?>("192.168.1.20/24")

    // MARK: - Measurements belong to the network they were made on (reviews, round 6)

    /// In Manual nothing looks again after a move, so the last network's router, latency,
    /// reachability and chart must not stay on Home as this network's.
    @Test func inManualAnotherNetworkDoesNotShowTheLastNetworksMeasurements() async {
        defaults.set(0, forKey: AppSettings.Keys.autoRefreshInterval)
        let ping = answeringPing()
        let vm = makeVM(gatewayService: gatewayService(ping, routed: routerAddress))
        await vm.refresh()
        #expect(vm.gatewayLatency == 10)
        #expect(vm.routerReachable == true)
        #expect(vm.latencyHistory == [10])

        addresses.value = "10.0.0.20/24"
        join.noteResume()
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 1)
        #expect(vm.gateway == nil)
        #expect(vm.gatewayLatency == nil)
        #expect(vm.routerReachable == nil)
        #expect(vm.latencyHistory.isEmpty)
    }

    /// Home draws again only when something it observes changes, and the join clock is not
    /// observed. Every join the dashboard's tick sees must make Home read the gateway again:
    /// here the second, after a resume has already dropped the badge's own result.
    @Test func homeReadsTheGatewayAgainAfterEveryJoin() async {
        defaults.set(0, forKey: AppSettings.Keys.autoRefreshInterval)
        let vm = makeVM(gatewayService: gatewayService(answeringPing(), routed: routerAddress))
        await vm.refresh()
        join.noteResume()
        await vm.autoRefreshTick()
        #expect(vm.gatewayLatency == 10)

        let readAgain = Shifting(false)
        withObservationTracking {
            _ = (vm.gateway, vm.gatewayLatency, vm.routerReachable, vm.latencyHistory)
        } onChange: {
            readAgain.value = true
        }
        addresses.value = "10.0.0.20/24"
        join.noteResume()
        await vm.autoRefreshTick()
        #expect(readAgain.value)
        #expect(vm.gatewayLatency == nil)
    }

    /// The join arrives before the interface has its new address, and no further join follows.
    /// The tick still notices that the service no longer gives out the gateway, so Home reads
    /// it again instead of drawing the last network's values on.
    @Test func homeReadsTheGatewayAgainWhenTheInterfaceUpdatesAfterTheJoin() async {
        defaults.set(0, forKey: AppSettings.Keys.autoRefreshInterval)
        let vm = makeVM(gatewayService: gatewayService(answeringPing(), routed: routerAddress))
        await vm.refresh()
        join.noteResume()
        await vm.autoRefreshTick()
        #expect(vm.gatewayLatency == 10)

        let readAgain = Shifting(false)
        withObservationTracking {
            _ = (vm.gateway, vm.gatewayLatency, vm.routerReachable, vm.latencyHistory, vm.gatewayAddressText)
        } onChange: {
            readAgain.value = true
        }
        addresses.value = "10.0.0.20/24"
        await vm.autoRefreshTick()
        #expect(readAgain.value)
        #expect(vm.gatewayAddressText == "Pull to refresh")
    }

    /// Coming back to the foreground on the same network moves the join clock too. In Manual
    /// nothing looks again, and what was measured on this network stays.
    @Test func inManualAResumeOnTheSameNetworkKeepsTheMeasurements() async {
        defaults.set(0, forKey: AppSettings.Keys.autoRefreshInterval)
        let ping = answeringPing()
        let vm = makeVM(gatewayService: gatewayService(ping, routed: routerAddress))
        await vm.refresh()

        join.noteResume()
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 1)
        #expect(vm.gatewayLatency == 10)
        #expect(vm.routerReachable == true)
        #expect(vm.latencyHistory == [10])
    }

    /// Leaving Home cancels the refresh under way. Its ping stream ends without a reply, which
    /// says nothing about the router.
    @Test func aCancelledProbeIsNotAGatewayThatStoppedAnswering() async {
        let ping = answeringPing()
        let vm = makeVM(gatewayService: gatewayService(ping, routed: routerAddress))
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
        let vm = makeVM(gatewayService: gatewayService(MockPingService(), routed: routerAddress))
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    // MARK: - A guess, or nothing at all (lead review rounds 4 and 5 on PR #738)

    /// The routing table named no gateway. A silent first host is no evidence that a router is gone.
    @Test func aGuessedAddressThatIsSilentIsNotAFailure() async {
        let vm = makeVM(gatewayService: gatewayService(MockPingService(), routed: nil))
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    /// Nor is a guessed address that answered and then stopped: it may never have been the router.
    @Test func aGuessedAddressThatStopsAnsweringIsNotAFailure() async {
        let ping = answeringPing()
        let vm = makeVM(gatewayService: gatewayService(ping, routed: nil))
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)

        ping.mockResults = []
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)
    }

    /// No route and no IPv4 address to guess from, through the real service: nothing is known.
    @Test func noRouteAndNoAddressIsNotAFailure() async {
        let vm = makeVM(gatewayService: gatewayService(MockPingService(), routed: nil, guess: nil))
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

    /// An inconclusive look was still made on one network: after a join the loop looks again at
    /// once, as it does for any other result.
    @Test func aJoinAfterAGuessIsFollowedByAnotherLook() async {
        let ping = MockPingService()
        let vm = makeVM(gatewayService: gatewayService(ping, routed: nil))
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
        let vm = makeVM(gatewayService: gatewayService(ping, routed: nil))
        await vm.refresh()
        #expect(ping.pingCallCount == 1)

        monitor.connectionType = .wifi
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 2)

        // Once looked at on this path, the loop goes back to waiting out the interval.
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 2)
    }

    /// And when there was not even an address to guess: the look still belongs to its network.
    @Test func aJoinAfterALookWithNoAddressIsFollowedByAnotherLook() async {
        let vm = makeVM()
        await vm.refresh()
        join.noteResume()
        await vm.autoRefreshTick()
        #expect(gateway.detectCallCount == 2)
        await expectNoFurtherLook(vm)
    }

}

extension DashboardGatewayProvenanceTests {
    // MARK: - Home's own records belong to the network they were made on (reviews, round 9)

    /// In Manual nothing looks again by itself. A NO GATEWAY made on one network must not go
    /// on showing once any part of the network reads differently, join or no join.
    @Test func inManualNoGatewayDoesNotOutliveTheNetworkItWasMadeOn() async {
        defaults.set(0, forKey: AppSettings.Keys.autoRefreshInterval)
        let vm = makeVM()
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: 2)
        await vm.refresh()
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: nil)
        await vm.refresh()
        #expect(vm.monitoringBadge == .noGateway)

        addresses.value = "10.0.0.20/24"
        #expect(vm.monitoringBadge == .manual)
        await vm.autoRefreshTick()
        #expect(vm.monitoringBadge == .manual)
        #expect(gateway.detectCallCount == 2)
    }

    /// Another network whose router has the same address: under the same join, with only the
    /// phone's own addresses reading differently. Its router has not answered here, so its
    /// silence is not NO GATEWAY. `interval` 0 is Manual.
    @Test(arguments: [0, 60])
    func aRouterAddressReusedOnAnotherNetworkHasNotAnsweredThere(interval: Int) async {
        defaults.set(interval, forKey: AppSettings.Keys.autoRefreshInterval)
        let vm = makeVM()
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: 2)
        await vm.refresh()

        addresses.value = "10.0.0.20/24"
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: nil)
        await vm.refresh()
        #expect(vm.monitoringBadge == (interval == 0 ? .manual : .live))
    }

    /// The same when the service lets its result go and the tick sees it: the earlier answer
    /// goes with it.
    @Test func anAnswerDoesNotOutliveAResultTheServiceLetGo() async {
        defaults.set(60, forKey: AppSettings.Keys.autoRefreshInterval)
        let ping = answeringPing()
        let vm = makeVM(gatewayService: gatewayService(ping, routed: routerAddress))
        await vm.refresh()
        await vm.autoRefreshTick()

        addresses.value = "10.0.0.20/24"
        ping.mockResults = []
        await vm.autoRefreshTick()
        #expect(ping.pingCallCount == 2)
        #expect(vm.monitoringBadge == .live)
    }

    /// The router answers; one read of the routing table then names no gateway; the next names
    /// the router again and it is silent. The inconclusive look in between neither made nor
    /// erased the router's history on this network.
    @Test func anInconclusiveLookDoesNotEraseAnEarlierAnswer() async {
        let vm = makeVM()
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: 2)
        await vm.refresh()

        gateway.isGuess = true
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: nil)
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)

        gateway.isGuess = false
        await vm.refresh()
        #expect(vm.monitoringBadge == .noGateway)
    }

    /// The same when the inconclusive look had no address to guess.
    @Test func aLookWithNoAddressDoesNotEraseAnEarlierAnswer() async {
        let vm = makeVM()
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: 2)
        await vm.refresh()

        gateway.gateway = nil
        await vm.refresh()
        #expect(vm.monitoringBadge == .live)

        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: nil)
        await vm.refresh()
        #expect(vm.monitoringBadge == .noGateway)
    }

    /// A guessed address is shown as an address. Its reply is not the router's latency, and
    /// neither its reply nor its silence says whether the router can be reached.
    @Test func aGuessedAddressIsNotARouterMeasurement() async {
        let vm = makeVM()
        gateway.isGuess = true
        gateway.gateway = GatewayInfo(ipAddress: routerAddress, latency: 5)
        await vm.refresh()
        #expect(vm.gateway?.ipAddress == routerAddress)
        #expect(vm.routedGateway == nil)
        #expect(vm.gatewayLatency == nil)
        #expect(vm.routerReachable == nil)
        #expect(vm.recentEvents.contains { $0.tool == "Gateway" } == false)

        gateway.isGuess = false
        await vm.refresh()
        #expect(vm.routedGateway == GatewayInfo(ipAddress: routerAddress, latency: 5))
        #expect(vm.gatewayLatency == 5)
        #expect(vm.routerReachable == true)
        #expect(vm.recentEvents.contains { $0.tool == "Gateway" })
    }
}
