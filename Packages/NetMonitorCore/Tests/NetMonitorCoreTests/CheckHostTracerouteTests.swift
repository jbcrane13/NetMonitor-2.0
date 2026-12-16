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

    // MARK: - A target that answers the first probe (#747)

    private typealias Link = LinkFixtures

    /// The target answers the TTL-1 probe, as every reachable target does on a device that
    /// ignores `IP_TTL`.
    private static let echo: TracerouteService.Peek = { target in
        ICMPResponse(kind: .echoReply(sequence: 1), sourceIP: target, rtt: 4.2)
    }

    /// Traces `host` and returns its hops and the requests made of check-host.net.
    private static func trace(
        _ host: String, peek: @escaping TracerouteService.Peek, evidence: LinkEvidence,
        tcpProbe: TracerouteService.TCPProbe? = nil
    ) async -> (hops: [TracerouteHop], requests: [String]) {
        let stub = StubCheckHost { _ in Self.oneHop }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            peek: peek, isOnLink: evidence.isOnLink, tcpProbe: tcpProbe
        )
        var hops: [TracerouteHop] = []
        for await hop in await service.trace(host: host, maxHops: 3, timeout: 0.2) {
            hops.append(hop)
        }
        return (hops, stub.requests)
    }

    private static func expectOneHop(_ trace: (hops: [TracerouteHop], requests: [String]), at address: String) {
        #expect(trace.hops.map(\.hopNumber) == [1])
        #expect(trace.hops.first?.ipAddress == address)
        #expect(trace.hops.first?.isTimeout == false)
        #expect(trace.requests.isEmpty)
    }

    /// One unanswered hop: no route is claimed.
    private static func expectNoRoute(_ trace: (hops: [TracerouteHop], requests: [String])) {
        #expect(trace.hops.map(\.hopNumber) == [1])
        #expect(trace.hops.first?.isTimeout == true)
        #expect(trace.hops.first?.ipAddress == nil)
        #expect(trace.hops.first?.times.isEmpty == true)
        #expect(trace.requests.isEmpty)
    }

    @Test("a target in the Wi-Fi subnet, sent from Wi-Fi with no gateway on its route, is one hop")
    func connectedTargetIsOneHop() async {
        let trace = await Self.trace("192.168.1.40", peek: Self.echo, evidence: Link.evidence(from: Link.wifi))

        Self.expectOneHop(trace, at: "192.168.1.40")
    }

    /// 127.0.0.0/8 never leaves the device, so it needs no evidence.
    @Test("loopback is one hop with nothing known about the device's links")
    func loopbackNeedsNoEvidence() async {
        let nothing = LinkEvidence(interfaces: [], source: nil, gatewayRoutes: nil)

        await Self.expectOneHop(Self.trace("127.0.0.1", peek: Self.echo, evidence: nothing), at: "127.0.0.1")
    }

    /// The target answers the first probe only because this device ignored `IP_TTL`; it is
    /// off every link, so no route is claimed and nothing is asked of check-host.net.
    @Test("a private target beyond a router gets no route, and no remote request", arguments: [
        "192.168.2.40", "10.20.0.10", "172.16.4.1", "100.64.0.9", "169.254.10.20"
    ])
    func routedPrivateTargetIsNotOneHop(address: String) async {
        await Self.expectNoRoute(Self.trace(address, peek: Self.echo, evidence: Link.evidence(from: Link.wifi)))
    }

    // MARK: - Tunnels (#747 rounds 2-3)

    /// A mesh VPN peer (100.102.2.70) is on no link this device can see, so it is unknown,
    /// whatever its reply looked like (#747 round 3). ``LinkEvidenceTests`` has the rule.
    @Test("a target that answers the first probe through a tunnel gets no route unless it is the tunnel's far end", arguments: [
        ("100.102.2.70", "mesh"), ("10.20.0.10", "site"), ("10.8.0.77", "site")
    ])
    func targetBehindATunnelIsNotOneHop(address: String, tunnel: String) async {
        let source = tunnel == "mesh" ? Link.meshTunnel : Link.siteTunnel

        await Self.expectNoRoute(Self.trace(address, peek: Self.echo, evidence: Link.evidence(from: source)))
    }

    @Test("a site VPN's server, the tunnel's far end, is one hop")
    func tunnelFarEndIsOneHop() async {
        await Self.expectOneHop(Self.trace("10.8.0.1", peek: Self.echo, evidence: Link.evidence(from: Link.siteTunnel)), at: "10.8.0.1")
    }

    // MARK: - The selected route must agree with the link (#747 round 3)

    private static let noSocket: TracerouteService.Peek = { _ in nil }
    /// With no ICMP socket, on a device that ignores `IP_TTL` on TCP too: reached at any TTL.
    private static let tcpReached: TracerouteService.TCPProbe = { _, _ in .connected(3) }

    /// A VPN's host route sends 192.168.1.40 into the tunnel although Wi-Fi's /24 covers it:
    /// the kernel sends from the tunnel's address, so the Wi-Fi subnet proves nothing.
    @Test("a Wi-Fi subnet address that a VPN host route takes into the tunnel gets no route", arguments: [true, false])
    func vpnRouteOverridingTheSubnetIsNotOneHop(hasICMPSocket: Bool) async {
        let evidence = Link.evidence(from: Link.siteTunnel)

        #expect(!evidence.isOnLink("192.168.1.40"))
        await Self.expectNoRoute(
            Self.trace("192.168.1.40", peek: hasICMPSocket ? Self.echo : Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached)
        )
    }

    /// A host route sends 192.168.1.40 to a router on Wi-Fi itself: same interface, same
    /// subnet, but the target is behind that router.
    @Test("a Wi-Fi subnet address with a host route through a gateway on Wi-Fi gets no route", arguments: [true, false])
    func gatewayRouteOnTheSameInterfaceIsNotOneHop(hasICMPSocket: Bool) async {
        let evidence = Link.evidence(from: Link.wifi, gatewayRoutes: [Link.defaultRoute, Link.hostRoute("192.168.1.40")])

        #expect(!evidence.isOnLink("192.168.1.40"))
        #expect(evidence.isOnLink("192.168.1.41"))
        await Self.expectNoRoute(
            Self.trace("192.168.1.40", peek: hasICMPSocket ? Self.echo : Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached)
        )
    }

    /// When the selected source or the routing table can't be read, the distance is unknown.
    @Test("without the selected source or the routing table, a subnet address is not on-link")
    func unreadableEvidenceIsUnknown() async {
        #expect(!Link.evidence(from: nil).isOnLink("192.168.1.40"))
        #expect(!Link.evidence(from: Link.wifi, gatewayRoutes: nil).isOnLink("192.168.1.40"))
        await Self.expectNoRoute(Self.trace("192.168.1.40", peek: Self.echo, evidence: Link.evidence(from: Link.wifi, gatewayRoutes: nil)))
    }

    // MARK: - No ICMP socket (#747 round 2)

    @Test("with no ICMP socket, a private target reached at TTL 1 over TCP gets no route")
    func tcpReachAtFirstHopIsNotARoute() async {
        let trace = await Self.trace("10.20.0.10", peek: Self.noSocket, evidence: Link.evidence(from: Link.wifi), tcpProbe: Self.tcpReached)

        Self.expectNoRoute(trace)
    }

    @Test("with no ICMP socket, a target in the Wi-Fi subnet reached at TTL 1 over TCP is one hop")
    func tcpReachOfAConnectedTargetIsOneHop() async {
        let trace = await Self.trace("192.168.1.40", peek: Self.noSocket, evidence: Link.evidence(from: Link.wifi)) { _, _ in .refused(3) }

        Self.expectOneHop(trace, at: "192.168.1.40")
    }

    /// A device that honours the TTL keeps its trace: silent routers, then the target.
    @Test("with no ICMP socket, a private target reached at TTL 3 over TCP is traced")
    func tcpTraceBeyondARouterIsKept() async {
        let trace = await Self.trace("10.20.0.10", peek: Self.noSocket, evidence: Link.evidence(from: Link.wifi)) { _, ttl in
            ttl < 3 ? .timeout : .connected(9)
        }

        #expect(trace.hops.map(\.ipAddress) == [nil, nil, "10.20.0.10"])
        #expect(trace.requests.isEmpty)
    }

    // MARK: - Stopping (#747)

    /// Holds a peek's answer until it is released (10 s at most).
    private actor HeldPeek {
        private var released = false
        private(set) var isWaiting = false

        func answer(_ response: ICMPResponse) async -> ICMPResponse {
            isWaiting = true
            for _ in 0 ..< 10000 where !released {
                try? await Task.sleep(for: .milliseconds(1))
            }
            return response
        }

        func release() {
            released = true
        }
    }

    private static func collect(_ stream: AsyncStream<TracerouteHop>) -> Task<[TracerouteHop], Never> {
        Task {
            var hops: [TracerouteHop] = []
            for await hop in stream {
                hops.append(hop)
            }
            return hops
        }
    }

    /// A trace stopped during the first probe shows nothing that probe found, and asks
    /// check-host.net nothing: a connected target, a private one beyond a router, a public one.
    @Test("a trace stopped during the first probe shows no hop and makes no request", arguments: [
        "192.168.1.40", "10.20.0.10", "203.0.113.9"
    ])
    func stoppingDuringThePeekShowsNoHops(address: String) async {
        let held = HeldPeek()
        let stub = StubCheckHost { _ in Self.oneHop }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            peek: { target in await held.answer(ICMPResponse(kind: .echoReply(sequence: 1), sourceIP: target, rtt: 4.2)) },
            isOnLink: Link.evidence(from: Link.wifi).isOnLink, tcpProbe: Self.tcpReached
        )

        let collected = await Self.collect(service.trace(host: address, maxHops: 2, timeout: 0.2))
        for _ in 0 ..< 5000 where await !held.isWaiting {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(await held.isWaiting)
        await service.stop()
        await held.release()

        #expect(await collected.value.isEmpty)
        #expect(stub.requests.isEmpty)
    }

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
            peek: Self.echo, isOnLink: { _ in false }, tcpProbe: { _, _ in .timeout }
        )

        let collected = await Self.collect(service.trace(host: "203.0.113.9", maxHops: 2, timeout: 0.2))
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
