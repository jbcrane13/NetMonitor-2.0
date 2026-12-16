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

    // MARK: - A target that answers the first probe (#747 round 1)

    /// A device that ignores `IP_TTL`: every target that answers at all answers the TTL-1 probe.
    private static let echoAtFirstHop: TracerouteService.Peek = { target in
        ICMPResponse(kind: .echoReply(sequence: 1), sourceIP: target, rtt: 4.2)
    }

    /// 192.168.1.0/24, this device at .20.
    private static let homeNetwork = NetworkUtilities.IPv4Network(
        networkAddress: 0xC0A8_0100, broadcastAddress: 0xC0A8_01FF, interfaceAddress: 0xC0A8_0114, netmask: 0xFFFF_FF00
    )

    /// Traces `host` on a device connected to `networks` whose TTL-1 probe is answered by the target.
    private static func traceAnsweredAtFirstHop(
        _ host: String, connectedTo networks: [NetworkUtilities.IPv4Network]
    ) async -> (hops: [TracerouteHop], requests: [String]) {
        let stub = StubCheckHost { _ in Self.oneHop }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            peek: echoAtFirstHop, connectedNetworks: { networks }
        )
        var hops: [TracerouteHop] = []
        for await hop in await service.trace(host: host, maxHops: 2, timeout: 0.2) {
            hops.append(hop)
        }
        return (hops, stub.requests)
    }

    @Test("a target on a connected network that answers the first probe is one hop")
    func connectedTargetIsOneHop() async {
        let trace = await Self.traceAnsweredAtFirstHop("192.168.1.40", connectedTo: [Self.homeNetwork])

        #expect(trace.hops.map(\.hopNumber) == [1])
        #expect(trace.hops.first?.ipAddress == "192.168.1.40")
        #expect(trace.hops.first?.times == [4.2])
        #expect(trace.requests.isEmpty)
    }

    @Test("loopback and link-local targets are one hop whatever the device is connected to", arguments: ["127.0.0.1", "169.254.10.20"])
    func onLinkTargetIsOneHop(address: String) async {
        let trace = await Self.traceAnsweredAtFirstHop(address, connectedTo: [])

        #expect(trace.hops.map(\.ipAddress) == [address])
        #expect(trace.requests.isEmpty)
    }

    /// The first probe's answer proves nothing when the target is beyond a router: on a device
    /// that ignores `IP_TTL` it comes back from any distance. No route is claimed, and the
    /// target still isn't sent to check-host.net.
    @Test("a private target on no connected network gets no route, and no remote request", arguments: [
        "10.20.0.10", "192.168.2.40", "172.16.5.1", "100.64.0.9"
    ])
    func routedPrivateTargetIsNotOneHop(address: String) async {
        let trace = await Self.traceAnsweredAtFirstHop(address, connectedTo: [Self.homeNetwork])

        #expect(trace.hops.map(\.hopNumber) == [1])
        #expect(trace.hops.first?.isTimeout == true)
        #expect(trace.hops.first?.ipAddress == nil)
        #expect(trace.hops.first?.times.isEmpty == true)
        #expect(trace.requests.isEmpty)
    }

    // MARK: - Stopping during a poll (#747 round 1)

    @Test("a trace stopped while a poll is in flight shows none of the hops that poll returns")
    func stoppingDuringAPollShowsNoHops() async {
        let release = DispatchSemaphore(value: 0)
        // The poll's answer is held until the trace has been stopped (10 s at most).
        let stub = StubCheckHost { _ in
            _ = release.wait(timeout: .now() + 10)
            return Self.oneHop
        }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            peek: Self.echoAtFirstHop, connectedNetworks: { [] }
        )

        let stream = await service.trace(host: "203.0.113.9", maxHops: 2, timeout: 0.2)
        let collected = Task { () -> [TracerouteHop] in
            var hops: [TracerouteHop] = []
            for await hop in stream {
                hops.append(hop)
            }
            return hops
        }
        for _ in 0 ..< 5000 where stub.polls == 0 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(stub.polls == 1)
        await service.stop()
        release.signal()

        #expect(await collected.value.isEmpty)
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

    /// An error or an empty result is not a route: the caller falls back to its own probes.
    @Test("a result in which no hop answered is no route", arguments: [
        #"{"ir1.node.check-host.net":[[null]]}"#,
        #"{"ir1.node.check-host.net":[[[{}],[{}],[{"query_times":[null,null,null]}]]]}"#
    ])
    func silentResultIsNoRoute(body: String) async {
        let stub = StubCheckHost { _ in body }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1))

        #expect(await checkHost.hops(to: "203.0.113.9") { true } == nil)
        #expect(stub.polls == 1)
    }

    @Test("times given as numbers are read like times given as strings")
    func numericTimesAreRead() {
        let body = #"{"ir1.node.check-host.net":[[[{"host":"203.0.113.1","query_times":[1.5,"2.25",null,3]}]]]}"#

        guard case .hops(let hops) = CheckHostTraceroute.parseResult(Data(body.utf8)) else {
            Issue.record("the result did not parse into hops")
            return
        }

        #expect(hops.map(\.times) == [[1.5, 2.25, 3]])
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
