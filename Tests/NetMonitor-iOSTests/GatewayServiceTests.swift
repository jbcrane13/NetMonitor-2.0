import Testing
import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore
import os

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
        return GatewayService(pingService: ping, gatewayIPProvider: { gatewayIP }, routedIPProvider: { gatewayIP })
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
        let svc = GatewayService(pingService: ping, gatewayIPProvider: { nil }, routedIPProvider: { nil })

        await svc.detectGateway()

        #expect(svc.latencyHistory.isEmpty)
    }

    /// #783: an address the routing table didn't give is a guess.
    @Test(arguments: [(String?.some("192.168.1.1"), false), (String?.some("192.168.1.254"), true), (String?.none, true)])
    func detectGatewaySaysWhenItsAddressIsAGuess(routed: String?, assumed: Bool) async {
        let svc = GatewayService(
            pingService: MockPingService(), gatewayIPProvider: { "192.168.1.1" }, routedIPProvider: { routed }
        )

        await svc.detectGateway()

        #expect(svc.gateway?.isAssumed == assumed)
    }

    /// #783: the address and whether it's a guess are read together; a route that changes while
    /// the ping runs doesn't turn a routed address into a guess.
    @Test func aRouteChangingDuringThePingDoesNotChangeWhatTheAddressWas() async {
        let route = OSAllocatedUnfairLock(initialState: "192.168.1.1")
        let svc = GatewayService(
            pingService: RouteChangingPingService(route: route), gatewayIPProvider: { "192.168.1.1" },
            routedIPProvider: { route.withLock { $0 } }
        )

        await svc.detectGateway()

        #expect(route.withLock { $0 } == "10.0.0.1", "the route changed during the ping")
        #expect(svc.gateway?.isAssumed == false)
    }
}

/// Changes the routed gateway while the ping runs.
private final class RouteChangingPingService: PingServiceProtocol {
    private let route: OSAllocatedUnfairLock<String>

    init(route: OSAllocatedUnfairLock<String>) {
        self.route = route
    }

    func ping(host _: String, count _: Int, timeout _: TimeInterval) async -> AsyncStream<PingResult> {
        route.withLock { $0 = "10.0.0.1" }
        return AsyncStream { $0.finish() }
    }

    func stop() async {}

    func calculateStatistics(_: [PingResult], requestedCount _: Int?) async -> PingStatistics? { nil }
}
