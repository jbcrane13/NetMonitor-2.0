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
    /// Runs once, just after the service has read the addresses: something that happens on
    /// another queue between two steps of the service.
    private let whenAddressesAreRead = Shifting<(@Sendable () -> Void)?>(nil)

    private func service(_ ping: MockPingService, routed: String?, guess: String? = nil) -> GatewayService {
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
}
