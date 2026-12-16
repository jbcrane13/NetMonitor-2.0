import Testing
import Foundation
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
        return GatewayService(pingService: ping, routedGatewayProvider: { gatewayIP }, guessedGatewayProvider: { nil })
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
        let svc = GatewayService(pingService: ping, routedGatewayProvider: { nil }, guessedGatewayProvider: { nil })

        await svc.detectGateway()

        #expect(svc.latencyHistory.isEmpty)
    }

    // MARK: - A routed gateway and a guessed address (#722, lead review round 3 on PR #738)

    private let reply = PingResult(sequence: 1, host: "192.168.1.1", ttl: 64, time: 10.0, isTimeout: false)

    /// No default route: the address is only the subnet's first host. Nothing answering there is
    /// no evidence of a gateway.
    @Test func aGuessedAddressThatDoesNotAnswerIsNoGateway() async {
        let svc = GatewayService(pingService: MockPingService(), routedGatewayProvider: { nil }, guessedGatewayProvider: { "192.168.1.1" })
        await svc.detectGateway()
        #expect(svc.gateway == nil)
    }

    @Test func aGuessedAddressThatAnswersIsTheGateway() async {
        let ping = MockPingService()
        ping.mockResults = [reply]
        let svc = GatewayService(pingService: ping, routedGatewayProvider: { nil }, guessedGatewayProvider: { "192.168.1.1" })
        await svc.detectGateway()
        #expect(svc.gateway == GatewayInfo(ipAddress: "192.168.1.1", latency: 10.0))
    }

    /// The routing table names it, so it is the gateway whether or not it answers pings.
    @Test func aRoutedGatewayThatIgnoresPingsIsStillTheGateway() async {
        let svc = makeService()
        await svc.detectGateway()
        #expect(svc.gateway == GatewayInfo(ipAddress: "192.168.1.1", latency: nil))
    }

    /// A probe cut short has measured nothing: the last measurement stands.
    @Test func aCancelledProbeLeavesTheLastGateway() async {
        let ping = MockPingService()
        ping.mockResults = [reply]
        let svc = GatewayService(pingService: ping, routedGatewayProvider: { "192.168.1.1" }, guessedGatewayProvider: { nil })
        await svc.detectGateway()

        ping.holdsStreamOpen = true
        let probe = Task { await svc.detectGateway() }
        while ping.pingCallCount < 2 {
            await Task.yield()
        }
        probe.cancel()
        await probe.value
        #expect(svc.gateway == GatewayInfo(ipAddress: "192.168.1.1", latency: 10.0))
    }
}
