import Testing
import NetMonitorCore
@testable import NetMonitor_iOS

#if DEBUG
/// #1026: the ping stand-in UI tests use. This suite's app starts without the UI-test switches.
@Suite("UITestFakePingService")
@MainActor
struct UITestFakePingServiceTests {
    private func results(_ service: UITestFakePingService, host: String, count: Int) async -> [PingResult] {
        var results: [PingResult] = []
        for await result in await service.ping(host: host, count: count, timeout: 2) {
            results.append(result)
        }
        return results
    }

    @Test func everyHostAnswersIn73Milliseconds() async {
        let service = UITestFakePingService()
        let replies = await results(service, host: "192.0.2.3", count: 3)
        #expect(replies.map(\.sequence) == [1, 2, 3])
        #expect(replies.allSatisfy { $0.host == "192.0.2.3" && !$0.isTimeout && $0.time == 73 })
        let statistics = await service.calculateStatistics(replies, requestedCount: 3)
        #expect(statistics?.avgTime == 73)
        #expect(statistics?.packetLoss == 0)
    }

    /// #749: the health score's second refresh has to come out lower.
    @Test func theWorseningStandInSlowsAfterItsFirstPing() async {
        let service = UITestFakePingService(worsens: true)
        for time in [73.0, 250, 250] {
            let replies = await results(service, host: "192.0.2.3", count: 2)
            #expect(replies.map(\.time) == [time, time])
        }
    }

    @Test func theSilentStandInNeverAnswers() async {
        let replies = await results(UITestFakePingService(answers: false), host: "192.0.2.1", count: 3)
        #expect(replies.count == 3)
        #expect(replies.allSatisfy { $0.isTimeout && $0.ttl == nil })
    }

    /// The silent stand-in answers nothing itself, so a reply can only come from the real service.
    @Test func loopbackGoesToTheRealService() async {
        let replies = await results(UITestFakePingService(answers: false), host: "127.0.0.1", count: 1)
        #expect(replies.count == 1)
        #expect(replies.first?.isTimeout == false)
    }

    /// Only an address counts as loopback: a name that starts with "127." could be anywhere.
    @Test func aNameThatStartsLikeLoopbackGetsTheStandIn() async {
        let replies = await results(UITestFakePingService(), host: "127.example.invalid", count: 1)
        #expect(replies.map(\.time) == [73])
    }

    @Test func nothingIsReplacedWithoutTheSwitch() {
        #expect(UITestBootstrap.pingService == nil)
        #expect(GatewayService.uiTestFixture == nil)
    }
}
#endif
