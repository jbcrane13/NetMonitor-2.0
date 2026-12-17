import Testing
import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore

/// #722: which network a gateway result belongs to, when two networks give the phone the same
/// address and netmask. After a join a finished result stands only if the phone's addresses
/// and the gateway the routing table names both read as they did; a probe in flight across a
/// join is dropped.
@Suite("Gateway network identity")
@MainActor
struct GatewayNetworkIdentityTests {
    private let join = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
    private let router = "192.168.1.1"
    private let addresses = Shifting<String?>("192.168.1.20/24")
    private let route = Shifting<String?>(nil)

    private func service(_ ping: MockPingService, routed: String?, guess: String? = nil) -> GatewayService {
        route.value = routed
        return GatewayService(
            pingService: ping, routedGateway: { [route] in route.value }, subnetGuess: { guess },
            addresses: { [addresses] in addresses.value }, joinClock: join
        )
    }

    private func answeringPing() -> MockPingService {
        let ping = MockPingService()
        ping.mockResults = [PingResult(sequence: 1, host: router, ttl: 64, time: 10.0, isTimeout: false)]
        return ping
    }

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

    /// Back on the Map behind another router that hands out the same addresses: it looks again.
    @Test func theMapLooksAgainBehindAnotherRouter() async throws {
        let suiteName = "GatewayNetworkIdentityTests.\(UUID().uuidString)"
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

    // MARK: - The network reads differently under one join (reviews, round 8)

    /// A join can be reported before the interface and the route settle. A detection made
    /// after it, on what still reads as the old network, is not the new network's: once the
    /// network reads differently, with no further join, the result ends.
    @Test func aResultEndsWhenTheNetworkReadsDifferentlyUnderTheSameJoin() async {
        let svc = service(answeringPing(), routed: router)
        join.noteResume()
        await svc.detectGateway()
        #expect(svc.gateway != nil)

        route.value = "192.168.1.254"
        #expect(svc.gateway == nil)
        #expect(svc.detection == nil)
        #expect(svc.latencyHistory.isEmpty)

        // And it does not come back when the old route reads again.
        route.value = router
        #expect(svc.gateway == nil)
    }

    /// The same while a probe is out: it started on what read as one network and ends on what
    /// reads as another, under one join. It is dropped, and later reads give nothing.
    @Test func aProbeIsDroppedWhenTheNetworkReadsDifferentlyBeforeItEnds() async {
        let ping = answeringPing()
        ping.holdsStreamOpen = true
        let svc = service(ping, routed: router)
        join.noteResume()
        let probe = Task { await svc.detectGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))

        addresses.value = "10.0.0.20/24"
        ping.finishHeldStreams()
        await probe.value
        #expect(svc.gateway == nil)
        #expect(svc.latencyHistory.isEmpty)
        #expect(svc.gateway == nil)
    }

    /// Under one join, a network that cannot be read for a moment is not proof of a move:
    /// the result stands, and still stands when it can be read again.
    @Test func anUnreadableNetworkUnderTheSameJoinIsNotProofOfAMove() async {
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()

        route.value = nil
        #expect(svc.gateway != nil)
        addresses.value = nil
        #expect(svc.gateway != nil)
        route.value = router
        addresses.value = "192.168.1.20/24"
        #expect(svc.gateway == GatewayInfo(ipAddress: router, latency: 10.0))
    }

    /// Back on the Map after the network settled behind another router under the same join.
    @Test func theMapLooksAgainWhenTheNetworkSettlesUnderTheSameJoin() async throws {
        let suiteName = "GatewayNetworkIdentityTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let ping = answeringPing()
        let map = makeMap(ping, defaults: defaults)
        join.noteResume()
        await map.startScan()
        #expect(ping.pingCallCount == 1)

        route.value = "192.168.1.254"
        #expect(map.gateway == nil)
        await map.startScan()
        #expect(ping.pingCallCount == 2)
    }

    // MARK: - Only part of the network can be read (reviews, round 9)

    /// The phone's addresses cannot be read (a wired adapter, say), but the routing table can.
    /// Under one join, a gateway that changed is still another network.
    @Test func aResultEndsWhenOnlyTheGatewayCanBeReadAndItChanges() async {
        addresses.value = nil
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()
        #expect(svc.gateway != nil)

        route.value = "192.168.1.254"
        #expect(svc.gateway == nil)
        #expect(svc.latencyHistory.isEmpty)
    }

    /// The same for a probe that is out when the gateway changes: this call established
    /// nothing, and nothing is stored.
    @Test func aProbeIsDroppedWhenOnlyTheGatewayCanBeReadAndItChangesBeforeItEnds() async {
        addresses.value = nil
        let ping = answeringPing()
        ping.holdsStreamOpen = true
        let svc = service(ping, routed: router)
        let probe = Task { await svc.detectGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))

        route.value = "192.168.1.254"
        ping.finishHeldStreams()
        #expect(await probe.value == nil)
        #expect(svc.gateway == nil)
    }

    /// And with only the addresses readable: addresses that changed are another network.
    @Test func aResultEndsWhenOnlyTheAddressesCanBeReadAndTheyChange() async {
        let svc = service(answeringPing(), routed: nil, guess: router)
        await svc.detectGateway()
        #expect(svc.gateway != nil)

        addresses.value = "10.0.0.20/24"
        #expect(svc.gateway == nil)
    }

    /// The router answers on A. A look then reads nothing at all, and the next, under the
    /// same join, reads B. B's history starts with B's own reply: the unreadable look in
    /// between proved nothing about where the history was measured.
    @Test func historyDoesNotCrossAnUnreadableLookOntoAnotherNetwork() async {
        let ping = answeringPing()
        let svc = service(ping, routed: router)
        await svc.detectGateway()
        #expect(svc.latencyHistory == [10])

        addresses.value = nil
        route.value = nil
        #expect(await svc.detectGateway() == .unavailable(guess: nil))

        addresses.value = "10.0.0.20/24"
        route.value = "10.0.0.1"
        ping.mockResults = [PingResult(sequence: 1, host: "10.0.0.1", ttl: 64, time: 7, isTimeout: false)]
        await svc.detectGateway()
        #expect(svc.latencyHistory == [7])
    }

    /// With the last look unreadable, the history is still not given out on what reads as
    /// another network.
    @Test func historyIsNotGivenOutOnWhatReadsAsAnotherNetworkAfterAnUnreadableLook() async {
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()
        addresses.value = nil
        route.value = nil
        await svc.detectGateway()

        addresses.value = "10.0.0.20/24"
        route.value = "10.0.0.1"
        #expect(svc.latencyHistory.isEmpty)
    }
}
