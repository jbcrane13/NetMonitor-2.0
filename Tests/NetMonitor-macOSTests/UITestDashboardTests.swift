import Testing
import Foundation
import NetMonitorCore
@testable import NetMonitor_macOS

@Suite("Mac dashboard network fixtures (#1153)")
struct UITestDashboardTests {
    @Test(arguments: [UITestDashboard.Launch(arguments: [], environment: [:]),
                      UITestDashboard.Launch(arguments: ["--uitesting"], environment: [:]),
                      UITestDashboard.Launch(arguments: [], environment: ["UITEST_FAKE_ISP": "1", "UITEST_FAKE_PING": "1"])])
    func normalServicesAreSelectedWithoutBothOptIns(launch: UITestDashboard.Launch) {
        #expect(UITestDashboard.publicIPService(launch) == nil)
        #expect(UITestDashboard.pingService(launch) == nil)
        #expect(UITestDashboard.anchorPing(launch) == nil)
    }

    #if DEBUG
    @Test(arguments: ["UITEST_FAKE_ISP", "UITEST_FAKE_PING"])
    func eachSwitchIsIndependent(name: String) async throws {
        let launch = UITestDashboard.Launch(arguments: ["--uitesting"], environment: [name: "1"])
        let publicIP = UITestDashboard.publicIPService(launch)
        if name == "UITEST_FAKE_ISP" {
            let service = try #require(publicIP)
            #expect(try await service.lookup() == "192.0.2.42")
            #expect(UITestDashboard.pingService(launch) == nil)
            #expect(UITestDashboard.anchorPing(launch) == nil)
        } else {
            #expect(publicIP == nil)
            #expect(UITestDashboard.pingService(launch) != nil)
            let ping = try #require(UITestDashboard.anchorPing(launch))
            #expect(await ping("192.0.2.9") == 73)
        }
    }

    @Test(arguments: ["127.0.0.9", "127.example.invalid"])
    func onlyNumericLoopbackReachesTheRealPing(host: String) async throws {
        let launch = UITestDashboard.Launch(arguments: ["--uitesting"], environment: ["UITEST_FAKE_PING": "1"])
        let service = try #require(UITestDashboard.pingService(launch, real: MockLoopbackPing()))
        let replies: [Double] = await service.ping(host: host, count: 2, timeout: 1).reduce(into: []) { $0.append($1.time) }
        #expect(replies == (host == "127.0.0.9" ? [11] : [73, 73]))
    }
    #endif
}

private final class MockLoopbackPing: PingServiceProtocol {
    func ping(host: String, count: Int, timeout: TimeInterval) async -> AsyncStream<PingResult> {
        #expect(host == "127.0.0.9")
        return AsyncStream { continuation in
            continuation.yield(PingResult(sequence: 1, host: host, ttl: 64, time: 11))
            continuation.finish()
        }
    }

    func stop() async {}
    func calculateStatistics(_ results: [PingResult], requestedCount: Int?) async -> PingStatistics? { nil }
}
