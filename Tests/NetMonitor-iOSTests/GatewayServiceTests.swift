import Testing
import Foundation
import os
@testable import NetMonitor_iOS
import NetMonitorCore

@MainActor
struct GatewayServiceTests {

    /// Build a real GatewayService with a MockPingService and a fixed gateway IP.
    /// gatewayIP nil simulates "no gateway found".
    func makeService(
        pingResults: [PingResult] = [],
        gatewayIP: String? = "192.168.1.1"
    ) -> GatewayService {
        let ping = MockPingService()
        ping.mockResults = pingResults
        return GatewayService(pingService: ping, routeLookup: { gatewayIP.map { .gateway($0) } ?? .unavailable }, subnetGuess: { nil })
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

    @Test func detectGatewayWithNoGatewayDoesNotAddToHistory() async {
        let ping = MockPingService()
        let svc = GatewayService(pingService: ping, routeLookup: { .unavailable }, subnetGuess: { nil })

        await svc.detectGateway()

        #expect(svc.latencyHistory.isEmpty)
    }

    // MARK: - What counts as a gateway (#722, lead review rounds 3 and 4 on PR #738)

    private let reply = PingResult(sequence: 1, host: "192.168.1.1", ttl: 64, time: 10.0, isTimeout: false)

    private func answeringPing() -> MockPingService {
        let ping = MockPingService()
        ping.mockResults = [reply]
        return ping
    }

    /// The routing table names it, so it is the gateway whether or not it answers pings.
    @Test func aRoutedGatewayThatIgnoresPingsIsStillTheGateway() async {
        let svc = makeService()
        await svc.detectGateway()
        #expect(svc.gateway == GatewayInfo(ipAddress: "192.168.1.1", latency: nil))
    }

    /// The table was read and has no default route. A host that answers at the subnet's first
    /// address is some device, not a router, and is not even asked.
    @Test func aNetworkWithNoDefaultRouteHasNoGatewayEvenIfItsFirstHostAnswers() async {
        let ping = answeringPing()
        let svc = GatewayService(pingService: ping, routeLookup: { .noDefaultRoute }, subnetGuess: { "192.168.1.1" })
        await svc.detectGateway()
        #expect(svc.gateway == nil)
        #expect(ping.pingCallCount == 0)
    }

    /// The table could not be read, so the address is the subnet's first host. Answering does
    /// not make it a router.
    @Test func aGuessThatAnswersIsStillOnlyAGuess() async {
        let svc = GatewayService(pingService: answeringPing(), routeLookup: { .unavailable }, subnetGuess: { "192.168.1.1" })
        await svc.detectGateway()
        #expect(svc.gateway == GatewayInfo(ipAddress: "192.168.1.1", latency: 10.0, isGuessed: true))
    }

    /// Nor does silence show there is no router.
    @Test func aGuessThatDoesNotAnswerIsStillOnlyAGuess() async {
        let svc = GatewayService(pingService: MockPingService(), routeLookup: { .unavailable }, subnetGuess: { "192.168.1.1" })
        await svc.detectGateway()
        #expect(svc.gateway == GatewayInfo(ipAddress: "192.168.1.1", latency: nil, isGuessed: true))
    }

    /// The table is read once for each detection. A read that fails and would succeed a moment
    /// later gives a guess, never a routed gateway mistaken for one.
    @Test func theRouteIsLookedUpOncePerDetection() async {
        let lookups = OSAllocatedUnfairLock(initialState: 0)
        let svc = GatewayService(
            pingService: MockPingService(),
            routeLookup: {
                let earlier = lookups.withLock { count in
                    count += 1
                    return count - 1
                }
                return earlier == 0 ? .unavailable : .gateway("192.168.1.1")
            },
            subnetGuess: { "192.168.1.1" }
        )
        await svc.detectGateway()
        #expect(lookups.withLock { $0 } == 1)
        #expect(svc.gateway == GatewayInfo(ipAddress: "192.168.1.1", latency: nil, isGuessed: true))
    }

    @Test func noRouteInformationAndNoAddressIsNoGateway() async {
        let svc = GatewayService(pingService: MockPingService(), routeLookup: { .unavailable }, subnetGuess: { nil })
        await svc.detectGateway()
        #expect(svc.gateway == nil)
    }

    /// A probe cut short has measured nothing: the last measurement stands.
    @Test func aCancelledProbeLeavesTheLastGateway() async {
        let ping = answeringPing()
        let svc = GatewayService(pingService: ping, routeLookup: { .gateway("192.168.1.1") }, subnetGuess: { nil })
        await svc.detectGateway()

        ping.holdsStreamOpen = true
        let probe = Task { await svc.detectGateway() }
        #expect(await received(2, from: ping.probeStarts.stream))
        probe.cancel()
        await probe.value
        #expect(svc.gateway == GatewayInfo(ipAddress: "192.168.1.1", latency: 10.0))
    }
}
