import Testing
import Foundation
import os
@testable import NetMonitor_iOS
import NetMonitorCore

@MainActor
struct GatewayServiceTests {

    /// The network joins the service has seen; `noteResume()` is a move to another network.
    private let join = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)

    /// A real GatewayService over a mock ping. `routed` is what the routing table names;
    /// `guess` is the subnet's first host, nil when the phone has no IPv4 address.
    private func service(_ ping: MockPingService = MockPingService(), routed: String?, guess: String? = nil) -> GatewayService {
        route.value = routed
        return GatewayService(
            pingService: ping, routedGateway: { [route] in route.value }, subnetGuess: { guess },
            addresses: { [addresses, whenAddressesAreRead] in
                let read = addresses.value
                whenAddressesAreRead.value?()
                return read
            },
            joinClock: join
        )
    }

    /// What the service can read of which network the phone is on: its own addresses and the
    /// gateway the routing table names.
    private let addresses = Shifting<String?>("192.168.1.20/24")
    private let route = Shifting<String?>(nil)
    /// Runs once, just after the service has read the addresses: something that happens on
    /// another queue between two steps of the service.
    private let whenAddressesAreRead = Shifting<(@Sendable () -> Void)?>(nil)

    /// A join that leaves the phone's address and netmask as they were, behind another router:
    /// two networks that hand out the same addresses.
    private func moveBehindAnotherRouter() {
        route.value = "192.168.1.254"
        join.noteResume()
    }

    private func makeMap(_ ping: MockPingService, defaults: UserDefaults) -> NetworkMapViewModel {
        NetworkMapViewModel(
            deviceDiscoveryService: MockDeviceDiscoveryService(),
            gatewayService: service(ping, routed: router),
            bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            pingService: MockPingService(),
            userDefaults: defaults
        )
    }

    /// A join on which the phone's addresses change too.
    private func moveToAnotherNetwork() {
        addresses.value = "10.0.0.20/24"
        join.noteResume()
    }

    func makeService(pingResults: [PingResult] = []) -> GatewayService {
        let ping = MockPingService()
        ping.mockResults = pingResults
        return service(ping, routed: "192.168.1.1")
    }

    @Test func latencyHistoryAccumulatesOnDetectGateway() async {
        let svc = makeService(pingResults: [
            PingResult(sequence: 1, host: "192.168.1.1", ttl: 64, time: 10.0, isTimeout: false)
        ])
        #expect(svc.latencyHistory.isEmpty)

        await svc.detectGateway()

        #expect(svc.latencyHistory.count == 1)
        #expect(svc.latencyHistory[0] == 10.0)
    }

    @Test func latencyHistoryCapAt60() async {
        let svc = makeService(pingResults: [
            PingResult(sequence: 1, host: "192.168.1.1", ttl: 64, time: 5.0, isTimeout: false)
        ])

        for _ in 0..<70 {
            await svc.detectGateway()
        }

        #expect(svc.latencyHistory.count <= 60)
        #expect(svc.latencyHistory.count == 60)
    }

    @Test func measureLatencyReturnsBestOfThree() async {
        let svc = makeService(pingResults: [
            PingResult(sequence: 1, host: "192.168.1.1", ttl: 64, time: 50.0, isTimeout: false),
            PingResult(sequence: 2, host: "192.168.1.1", ttl: 64, time: 20.0, isTimeout: false),
            PingResult(sequence: 3, host: "192.168.1.1", ttl: 64, time: 80.0, isTimeout: false)
        ])

        await svc.detectGateway()

        // latencyHistory stores newest-first; the best-of-three is 20ms
        #expect(svc.latencyHistory.first == 20.0)
    }

    // MARK: - What a detection establishes (#722, lead review rounds 3 to 5 on PR #738)

    private let router = "192.168.1.1"

    private func answeringPing() -> MockPingService {
        let ping = MockPingService()
        ping.mockResults = [PingResult(sequence: 1, host: router, ttl: 64, time: 10.0, isTimeout: false)]
        return ping
    }

    /// The routing table names it, so it is the gateway whether or not it answers pings.
    @Test func aRoutedGatewayThatIgnoresPingsIsStillTheGateway() async {
        let svc = service(routed: router)
        await svc.detectGateway()
        #expect(svc.detection == .routed(GatewayInfo(ipAddress: router, latency: nil)))
        #expect(svc.gateway == GatewayInfo(ipAddress: router, latency: nil))
    }

    /// The table named no gateway, so the address is the subnet's first host. Answering does
    /// not make it a router.
    @Test func aGuessThatAnswersIsStillOnlyAGuess() async {
        let svc = service(answeringPing(), routed: nil, guess: router)
        await svc.detectGateway()
        #expect(svc.detection == .unavailable(guess: GatewayInfo(ipAddress: router, latency: 10.0)))
        #expect(svc.detection?.routedGateway == nil)
        #expect(svc.gateway?.ipAddress == router)
    }

    /// Nor does silence show there is no router.
    @Test func aGuessThatDoesNotAnswerIsStillOnlyAGuess() async {
        let svc = service(routed: nil, guess: router)
        await svc.detectGateway()
        #expect(svc.detection == .unavailable(guess: GatewayInfo(ipAddress: router, latency: nil)))
    }

    /// A guessed host's replies are not the router's latency.
    @Test func aGuessAddsNothingToTheLatencyHistory() async {
        let svc = service(answeringPing(), routed: nil, guess: router)
        await svc.detectGateway()
        #expect(svc.latencyHistory.isEmpty)
    }

    /// No gateway in the table and no IPv4 address to guess from, as on an IPv6-only network:
    /// the outcome is "unavailable", said outright, and nothing is pinged.
    @Test func noRouteAndNoAddressIsUnavailableNotAbsent() async {
        let ping = MockPingService()
        let svc = service(ping, routed: nil)
        #expect(svc.detection == nil)
        await svc.detectGateway()
        #expect(svc.detection == .unavailable(guess: nil))
        #expect(svc.gateway == nil)
        #expect(svc.latencyHistory.isEmpty)
        #expect(ping.pingCallCount == 0)
    }

    /// The table is read once for each detection. A read that names nothing and would name the
    /// router a moment later gives a guess, never a routed gateway mistaken for one.
    @Test func theRouteIsLookedUpOncePerDetection() async {
        let lookups = OSAllocatedUnfairLock(initialState: 0)
        let svc = GatewayService(
            pingService: MockPingService(),
            routedGateway: {
                let earlier = lookups.withLock { count in
                    count += 1
                    return count - 1
                }
                return earlier == 0 ? nil : "192.168.1.1"
            },
            subnetGuess: { "192.168.1.1" },
            joinClock: join
        )
        await svc.detectGateway()
        #expect(lookups.withLock { $0 } == 1)
        #expect(svc.detection == .unavailable(guess: GatewayInfo(ipAddress: router, latency: nil)))
    }

    /// A probe cut short has measured nothing: on the same network the last measurement stands.
    @Test func aCancelledProbeLeavesTheLastGateway() async {
        let ping = answeringPing()
        let svc = service(ping, routed: router)
        await svc.detectGateway()

        ping.holdsStreamOpen = true
        let probe = Task { await svc.detectGateway() }
        #expect(await received(2, from: ping.probeStarts.stream))
        probe.cancel()
        await probe.value
        #expect(svc.gateway == GatewayInfo(ipAddress: router, latency: 10.0))
    }

    // MARK: - A result belongs to the network it was measured on (reviews, rounds 5 and 6)

    /// Map, Tools and the dashboard each show what their own service holds. After a move to
    /// another network that is the old network's router and its latencies.
    @Test func aGatewayFoundOnAnotherNetworkIsNotThisNetworks() async {
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()
        #expect(svc.gateway != nil)

        moveToAnotherNetwork()
        #expect(svc.gateway == nil)
        #expect(svc.detection == nil)
        #expect(svc.latencyHistory.isEmpty)
    }

    /// The join clock also moves when the app comes back to the foreground, and on a path
    /// update that changes nothing. With the phone's addresses unchanged, the gateway stands.
    @Test func aResumeOnTheSameNetworkKeepsTheGateway() async {
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()

        join.noteResume()
        #expect(svc.gateway == GatewayInfo(ipAddress: router, latency: 10.0))
        #expect(svc.latencyHistory == [10.0])

        // And the next detection adds to the same history.
        await svc.detectGateway()
        #expect(svc.latencyHistory == [10.0, 10.0])
    }

    /// Off Wi-Fi the phone's addresses cannot be read, and nothing then says that a join left
    /// it on the same network: the result does not stand.
    @Test func withNoReadableAddressAJoinEndsTheResult() async {
        addresses.value = nil
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()
        #expect(svc.gateway != nil)

        join.noteResume()
        #expect(svc.gateway == nil)
        #expect(svc.latencyHistory.isEmpty)
    }

    /// The first detection on another network starts its own history.
    @Test func anotherNetworkStartsItsOwnLatencyHistory() async {
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()
        moveToAnotherNetwork()
        await svc.detectGateway()
        #expect(svc.latencyHistory == [10.0])
    }

    /// The phone moves, and the detection on the new network is cut short: the old network's
    /// gateway is not left standing as if it were this one's.
    @Test func aDetectionInterruptedOnAnotherNetworkLeavesNoGateway() async {
        let ping = answeringPing()
        let svc = service(ping, routed: router)
        await svc.detectGateway()

        moveToAnotherNetwork()
        ping.holdsStreamOpen = true
        let probe = Task { await svc.detectGateway() }
        #expect(await received(2, from: ping.probeStarts.stream))
        probe.cancel()
        await probe.value
        #expect(svc.gateway == nil)
    }

    /// The phone moves while the gateway is being measured: the answer is the old network's.
    @Test func aDetectionThatSpansAMoveIsDropped() async {
        let ping = answeringPing()
        ping.holdsStreamOpen = true
        let svc = service(ping, routed: router)
        let probe = Task { await svc.detectGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))
        moveToAnotherNetwork()
        ping.finishHeldStreams()
        await probe.value
        #expect(svc.gateway == nil)
        #expect(svc.latencyHistory.isEmpty)
    }

    /// A probe in flight across any join is dropped, even when the network reads the same
    /// afterwards: the phone may have been elsewhere in between (A, then B, then A again), and
    /// only the join count says so.
    @Test func aDetectionThatSpansAnyJoinIsDropped() async {
        let ping = answeringPing()
        ping.holdsStreamOpen = true
        let svc = service(ping, routed: router)
        let probe = Task { await svc.detectGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))
        moveBehindAnotherRouter()
        route.value = router
        join.noteResume()
        ping.finishHeldStreams()
        await probe.value
        #expect(svc.gateway == nil)
        #expect(svc.latencyHistory.isEmpty)
    }

    /// A result finished on A stays A's: away to B and back, it is given out again on A, and
    /// was not given out on B.
    @Test func aFinishedResultIsGivenOutAgainBackOnItsNetwork() async {
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()
        route.value = "192.168.1.254"
        join.noteResume()
        route.value = router
        join.noteResume()
        #expect(svc.gateway == GatewayInfo(ipAddress: router, latency: 10.0))
    }

    // MARK: - Detections that overlap (Codex review, round 6)

    private func reply(_ time: Double) -> [PingResult] {
        [PingResult(sequence: 1, host: router, ttl: 64, time: time, isTimeout: false)]
    }

    /// Two detections under way: one started on the old network, one on the new.
    private func overlappingDetections() async -> (svc: GatewayService, ping: MockPingService, old: Task<Void, Never>, new: Task<Void, Never>) {
        let ping = MockPingService()
        ping.holdsStreamOpen = true
        let svc = service(ping, routed: router)
        let old = Task { await svc.detectGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))
        moveToAnotherNetwork()
        let new = Task { await svc.detectGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))
        return (svc, ping, old, new)
    }

    /// The new network's probe finishes first; the old network's slower one must not erase it.
    @Test func anOlderProbeThatFinishesLastDoesNotEraseTheNewerResult() async {
        let (svc, ping, old, new) = await overlappingDetections()
        ping.mockResults = reply(7)
        ping.finishHeldStream(2)
        await new.value
        #expect(svc.gateway == GatewayInfo(ipAddress: router, latency: 7))
        #expect(svc.isLoading)

        ping.mockResults = reply(99)
        ping.finishHeldStream(1)
        await old.value
        #expect(svc.gateway == GatewayInfo(ipAddress: router, latency: 7))
        #expect(svc.latencyHistory == [7])
        #expect(!svc.isLoading)
    }

    /// The old network's probe finishes first: it records nothing, and the service is still
    /// loading until the new network's probe is done.
    @Test func anOlderProbeThatFinishesFirstRecordsNothing() async {
        let (svc, ping, old, new) = await overlappingDetections()
        ping.mockResults = reply(99)
        ping.finishHeldStream(1)
        await old.value
        #expect(svc.gateway == nil)
        #expect(svc.isLoading)

        ping.mockResults = reply(7)
        ping.finishHeldStream(2)
        await new.value
        #expect(svc.gateway == GatewayInfo(ipAddress: router, latency: 7))
        #expect(svc.latencyHistory == [7])
        #expect(!svc.isLoading)
    }

    /// On one network, the detection that started later is the newer measurement, whichever
    /// finishes last.
    @Test func onOneNetworkTheLaterDetectionWins() async {
        let ping = MockPingService()
        ping.holdsStreamOpen = true
        let svc = service(ping, routed: router)
        let first = Task { await svc.detectGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))
        let second = Task { await svc.detectGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))

        ping.mockResults = reply(7)
        ping.finishHeldStream(2)
        await second.value
        ping.mockResults = reply(99)
        ping.finishHeldStream(1)
        await first.value
        #expect(svc.gateway == GatewayInfo(ipAddress: router, latency: 7))
        #expect(svc.latencyHistory == [7])
    }

    // MARK: - The Map

    /// The Map looks for the gateway only when it has none, so it must not take the last
    /// network's for this one's: coming back to the Map on another network looks again.
    @Test func theMapLooksAgainOnAnotherNetwork() async throws {
        let suiteName = "GatewayServiceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let ping = answeringPing()
        let map = makeMap(ping, defaults: defaults)
        await map.startScan()
        #expect(map.gateway?.ipAddress == router)
        #expect(ping.pingCallCount == 1)

        // Back on the Map after the app was in the background on the same network: no new look.
        join.noteResume()
        await map.startScan()
        #expect(ping.pingCallCount == 1)

        moveToAnotherNetwork()
        #expect(map.gateway == nil)
        await map.startScan()
        #expect(ping.pingCallCount == 2)
        #expect(map.gateway?.ipAddress == router)
    }

    // MARK: - The same addresses are not the same network (reviews, round 7)

    /// Two networks can give the phone the same address and netmask. After a join, the result
    /// stands only if the routing table still names the same gateway too.
    @Test func theSameAddressesBehindAnotherRouterAreAnotherNetwork() async {
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()
        #expect(svc.gateway != nil)

        moveBehindAnotherRouter()
        #expect(svc.gateway == nil)
        #expect(svc.detection == nil)
        #expect(svc.latencyHistory.isEmpty)
    }

    /// After a join the routing table can no longer be read: nothing proves the network is the
    /// same, so the result does not stand.
    @Test func aRouteThatCanNoLongerBeReadEndsTheResult() async {
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()

        route.value = nil
        join.noteResume()
        #expect(svc.gateway == nil)
    }

    /// A guessed address was never tied to a route, so nothing can prove it is still this
    /// network's after a join.
    @Test func aGuessDoesNotOutliveItsJoin() async {
        let svc = service(answeringPing(), routed: nil, guess: router)
        await svc.detectGateway()
        #expect(svc.gateway != nil)

        join.noteResume()
        #expect(svc.gateway == nil)
    }

    /// The join arrives before the interface has its new address. The result may stand while
    /// everything still reads as before, but not once the address changes, with no further
    /// join to say so. And once judged another network's, it does not come back.
    @Test func anInterfaceThatUpdatesAfterTheJoinStillEndsTheResult() async {
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()

        join.noteResume()
        #expect(svc.gateway != nil)

        addresses.value = "10.0.0.20/24"
        #expect(svc.gateway == nil)

        addresses.value = "192.168.1.20/24"
        #expect(svc.gateway == nil)
        #expect(svc.latencyHistory.isEmpty)
    }

    /// The phone moves behind another router while the gateway is being measured.
    @Test func aDetectionThatSpansAMoveBehindAnotherRouterIsDropped() async {
        let ping = answeringPing()
        ping.holdsStreamOpen = true
        let svc = service(ping, routed: router)
        let probe = Task { await svc.detectGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))
        moveBehindAnotherRouter()
        ping.finishHeldStreams()
        await probe.value
        #expect(svc.gateway == nil)
        #expect(svc.latencyHistory.isEmpty)
    }

    /// A probe finishes after a join, and the phone moves again while the service is deciding
    /// what to do with it. The result was never checked against the newest join and must not
    /// pass as measured under it.
    @Test func aResultIsNotStampedWithAJoinItWasNotCheckedAgainst() async {
        let ping = answeringPing()
        ping.holdsStreamOpen = true
        let svc = service(ping, routed: router)
        let probe = Task { await svc.detectGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))
        join.noteResume()

        whenAddressesAreRead.value = { [addresses, whenAddressesAreRead, join] in
            whenAddressesAreRead.value = nil
            addresses.value = "10.0.0.20/24"
            MainActor.assumeIsolated { join.noteResume() }
        }
        ping.finishHeldStreams()
        await probe.value
        #expect(svc.gateway == nil)
    }

    /// Back on the Map behind another router that hands out the same addresses: it looks again.
    @Test func theMapLooksAgainBehindAnotherRouter() async throws {
        let suiteName = "GatewayServiceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let ping = answeringPing()
        let map = makeMap(ping, defaults: defaults)
        await map.startScan()
        #expect(ping.pingCallCount == 1)

        moveBehindAnotherRouter()
        #expect(map.gateway == nil)
        await map.startScan()
        #expect(ping.pingCallCount == 2)
        #expect(map.gateway?.ipAddress == "192.168.1.254")
    }
}
