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
        GatewayService(pingService: ping, routedGateway: { routed }, subnetGuess: { guess }, joinClock: join)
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

    // MARK: - A gateway belongs to the network it was found on (two-axis review, round 5)

    /// Map and Tools each keep a service of their own and show what it holds. After a move to
    /// another network that is the old network's router.
    @Test func aGatewayFoundBeforeAJoinIsNotThisNetworks() async {
        let svc = service(answeringPing(), routed: router)
        await svc.detectGateway()
        #expect(svc.gateway != nil)

        join.noteResume()
        #expect(svc.gateway == nil)
        #expect(svc.detection == nil)
        #expect(svc.latencyHistory.isEmpty)
    }

    /// The phone moves, and the detection on the new network is cut short: the old network's
    /// gateway is not left standing as if it were this one's.
    @Test func aDetectionInterruptedAfterAJoinLeavesNoGateway() async {
        let ping = answeringPing()
        let svc = service(ping, routed: router)
        await svc.detectGateway()

        join.noteResume()
        ping.holdsStreamOpen = true
        let probe = Task { await svc.detectGateway() }
        #expect(await received(2, from: ping.probeStarts.stream))
        probe.cancel()
        await probe.value
        #expect(svc.gateway == nil)
    }

    /// The phone moves while the gateway is being measured: the answer is the old network's.
    @Test func aDetectionThatSpansAJoinIsDropped() async {
        let ping = answeringPing()
        ping.holdsStreamOpen = true
        let svc = service(ping, routed: router)
        let probe = Task { await svc.detectGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))
        join.noteResume()
        ping.finishHeldStreams()
        await probe.value
        #expect(svc.gateway == nil)
        #expect(svc.latencyHistory.isEmpty)
    }

    /// The Map looks for the gateway only when it has none, so it must not hold on to the last
    /// network's: after a join, opening the Map looks again.
    @Test func theMapLooksAgainAfterAJoin() async throws {
        let suiteName = "GatewayServiceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let ping = answeringPing()
        let discovery = MockDeviceDiscoveryService()
        let map = NetworkMapViewModel(
            deviceDiscoveryService: discovery,
            gatewayService: service(ping, routed: router),
            bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            pingService: MockPingService(),
            userDefaults: defaults
        )
        await map.startScan()
        #expect(map.gateway?.ipAddress == router)
        #expect(ping.pingCallCount == 1)

        join.noteResume()
        #expect(map.gateway == nil)
        await map.startScan()
        #expect(ping.pingCallCount == 2)
        #expect(map.gateway?.ipAddress == router)
    }
}
