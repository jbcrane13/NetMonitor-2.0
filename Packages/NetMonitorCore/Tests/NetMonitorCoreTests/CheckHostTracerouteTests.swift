import Foundation
import Testing
@testable import NetMonitorCore

/// The check-host.net traceroute fallback (#726). Every request goes to a per-session
/// stub; nothing leaves the machine.
@Suite("check-host.net traceroute (#726)")
struct CheckHostTracerouteTests {

    /// The requests a stub session received, and the answers it gives.
    private final class StubCheckHost: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [String] = []
        private let result: @Sendable (_ poll: Int) -> String

        /// - Parameter result: the body for the nth poll of the result (from 1).
        init(result: @escaping @Sendable (_ poll: Int) -> String) {
            self.result = result
        }

        var requests: [String] {
            lock.withLock { urls }
        }

        var polls: Int {
            requests.filter { $0.contains("/check-result/") }.count
        }

        func session() -> URLSession {
            MockURLProtocol.makeSession { request in
                let url = request.url?.absoluteString ?? ""
                let polls = self.lock.withLock { () -> Int in
                    self.urls.append(url)
                    return self.urls.filter { $0.contains("/check-result/") }.count
                }
                let body = url.contains("/check-traceroute")
                    ? #"{"ok":1,"request_id":"probe726","nodes":{"ir1.node.check-host.net":["ir","Iran","Tehran"]}}"#
                    : self.result(polls)
                let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200, httpVersion: nil, headerFields: nil)
                return (response ?? HTTPURLResponse(), Data(body.utf8))
            }
        }
    }

    private static let pending = #"{"ir1.node.check-host.net":null}"#
    private static let oneHop = #"{"ir1.node.check-host.net":[[[{"host":"203.0.113.1","query_times":["1.5"]}]]]}"#

    private static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: nil))
        return try Data(contentsOf: url)
    }

    // MARK: - One-hop targets

    private static func traceLoopback() async -> (hops: [TracerouteHop], requests: [String]) {
        let stub = StubCheckHost { _ in Self.oneHop }
        let service = TracerouteService(checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)))

        var hops: [TracerouteHop] = []
        for await hop in await service.trace(host: "127.0.0.1", maxHops: 2, timeout: 0.5) {
            hops.append(hop)
        }
        return (hops, stub.requests)
    }

    @Test("tracing loopback asks check-host.net nothing")
    func loopbackIsNotSentToCheckHost() async {
        let trace = await Self.traceLoopback()

        #expect(trace.requests.isEmpty)
    }

    /// Gated like `TracerouteServiceIntegrationTests`: whether the ICMP socket opens and
    /// loopback answers the probe depends on the host. The single reading shows the hop
    /// came from the TTL-1 probe; the TCP fallback takes three.
    @Test("tracing loopback shows one hop at 127.0.0.1, from the first probe", .enabled(if: LiveTestGate.isEnabled))
    func loopbackIsOneHop() async {
        let trace = await Self.traceLoopback()

        #expect(trace.hops.map(\.hopNumber) == [1])
        #expect(trace.hops.first?.ipAddress == "127.0.0.1")
        #expect(trace.hops.first?.times.count == 1)
    }

    @Test("a check-host.net node can't reach loopback, private, link-local or carrier-NAT addresses", arguments: [
        "127.0.0.1", "10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.1", "169.254.10.20", "100.64.0.1", "100.127.255.254"
    ])
    func nodeCannotReach(address: String) {
        #expect(!CheckHostTraceroute.canReach(address))
    }

    @Test("a check-host.net node can reach public addresses", arguments: [
        "1.1.1.1", "172.15.0.1", "172.32.0.1", "192.167.1.1", "100.63.0.1", "100.128.0.1", "203.0.113.9"
    ])
    func nodeCanReach(address: String) {
        #expect(CheckHostTraceroute.canReach(address))
    }

    // MARK: - Result shape

    /// The fixture is rebuilt from the three hop forms quoted in #726 (a real result from
    /// ir1.node.check-host.net, 2026-12-09); the issue elides the hops between them.
    @Test("the real result shape parses into its hops")
    func realResultShapeParses() throws {
        let data = try Self.fixture("check-host-traceroute-result-reconstructed.json")

        guard case .hops(let hops) = CheckHostTraceroute.parseResult(data) else {
            Issue.record("the result did not parse into hops")
            return
        }

        #expect(hops.map(\.hopNumber) == [1, 2, 3])
        #expect(hops.map(\.ipAddress) == ["185.105.238.193", nil, nil])
        #expect(hops.map(\.times) == [[0.23, 0.35, 0.25], [], []])
        #expect(hops.map(\.isTimeout) == [false, true, true])
    }

    @Test("a result whose node is still null is pending")
    func nullNodeIsPending() {
        guard case .pending = CheckHostTraceroute.parseResult(Data(Self.pending.utf8)) else {
            Issue.record("a null node was not read as pending")
            return
        }
    }

    // MARK: - Poll window

    @Test("the result is asked for over at least 45 seconds")
    func pollWindowCoversASlowResult() {
        let checkHost = CheckHostTraceroute()
        #expect(checkHost.pollSpacing * (checkHost.pollAttempts - 1) >= .seconds(45))
    }

    @Test("a result that is ready on the 14th poll (27 s at the real spacing) is returned")
    func slowResultIsReturned() async {
        let stub = StubCheckHost { poll in poll < 14 ? Self.pending : Self.oneHop }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1))

        let hops = await checkHost.hops(to: "203.0.113.9") { true }

        #expect(hops?.map(\.ipAddress) == ["203.0.113.1"])
        #expect(stub.polls == 14)
    }

    @Test("stopping the trace ends the wait at the next poll")
    func stoppingEndsTheWait() async {
        let stub = StubCheckHost { _ in Self.pending }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1))

        let hops = await checkHost.hops(to: "203.0.113.9") { stub.polls < 2 }

        #expect(hops == nil)
        #expect(stub.polls == 2)
    }
}
