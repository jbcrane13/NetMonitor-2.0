import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore

/// The check-host.net traceroute fallback (#726). Every request goes to a per-session
/// stub; nothing leaves the machine.
@Suite("check-host.net traceroute (#726)")
struct CheckHostTracerouteTests {

    /// The requests a stub session received, and the answers it gives.
    final class StubCheckHost: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [String] = []
        private let result: @Sendable (_ poll: Int) -> String
        private let pollStatus: Int
        private let submitStatus: Int
        private let submitBody: String?
        private let submitDelay: TimeInterval
        private let pollDelay: TimeInterval
        private let requestIDIsHost: Bool
        private let held = NSCondition()
        private var isReleased = false
        /// With `requestIDIsHost`, the body for a poll about that host; set before the first request.
        nonisolated(unsafe) var resultFor: (@Sendable (_ host: String) -> String)?

        /// - Parameter result: the body for the nth poll of the result (from 1).
        /// - Parameter pollStatus: the HTTP status every poll answers with.
        /// - Parameter submitStatus: the HTTP status the request for a trace answers with.
        /// - Parameter submitBody: what the request for a trace answers with, in place of an accepted one.
        /// - Parameter submitDelay: how long the request for a trace is held before it answers.
        /// - Parameter pollDelay: how long every poll is held before it answers.
        /// - Parameter requestIDIsHost: the request id is the host asked about, so polls can be told apart.
        init(
            pollStatus: Int = 200, submitStatus: Int = 200, submitBody: String? = nil, submitDelay: TimeInterval = 0,
            pollDelay: TimeInterval = 0, requestIDIsHost: Bool = false, result: @escaping @Sendable (_ poll: Int) -> String
        ) {
            self.pollStatus = pollStatus
            self.submitStatus = submitStatus
            self.submitBody = submitBody
            self.submitDelay = submitDelay
            self.pollDelay = pollDelay
            self.requestIDIsHost = requestIDIsHost
            self.result = result
        }

        var requests: [String] {
            lock.withLock { urls }
        }

        var polls: Int {
            requests.filter { $0.contains("/check-result/") }.count
        }

        /// Holds a request for `delay`, or until ``release()``.
        private func hold(for delay: TimeInterval) {
            let end = Date(timeIntervalSinceNow: delay)
            held.withLock {
                while !isReleased, held.wait(until: end) {}
            }
        }

        /// Lets every held request go. Every session's stub answers on one shared thread, so
        /// a request still held when its test ends would hold up the next test's requests.
        func release() {
            held.withLock {
                isReleased = true
                held.broadcast()
            }
        }

        func session() -> URLSession {
            MockURLProtocol.makeSession { request in
                let url = request.url?.absoluteString ?? ""
                let polls = self.lock.withLock { () -> Int in
                    self.urls.append(url)
                    return self.urls.filter { $0.contains("/check-result/") }.count
                }
                let isSubmit = url.contains("/check-traceroute")
                let asked = URLComponents(string: url)?.queryItems?.first { $0.name == "host" }?.value ?? ""
                let requestID = self.requestIDIsHost ? asked : "probe726"
                let delay = isSubmit ? self.submitDelay : self.pollDelay
                if delay > 0 {
                    self.hold(for: delay)
                }
                let body: String
                if isSubmit {
                    body = self.submitBody ?? #"{"ok":1,"request_id":"\#(requestID)","nodes":{"ir1.node.check-host.net":["ir","Iran","Tehran"]}}"#
                } else if self.requestIDIsHost, let resultFor = self.resultFor {
                    body = resultFor(request.url?.lastPathComponent ?? "")
                } else {
                    body = self.result(polls)
                }
                let status = url.contains("/check-traceroute") ? self.submitStatus : self.pollStatus
                let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: status, httpVersion: nil, headerFields: nil)
                return (response ?? HTTPURLResponse(), Data(body.utf8))
            }
        }
    }

    static let pending = #"{"ir1.node.check-host.net":null}"#
    static let oneHop = #"{"ir1.node.check-host.net":[[[{"host":"8.8.4.1","query_times":["1.5"]}]]]}"#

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
        "127.0.0.1", "10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.1", "169.254.10.20", "100.64.0.1", "100.127.255.254",
        "0.0.0.0", "192.0.2.1", "198.18.0.1", "198.51.100.7", "203.0.113.9", "224.0.0.251", "255.255.255.255"
    ])
    func nodeCannotReach(address: String) {
        #expect(!CheckHostTraceroute.canReach(address))
    }

    @Test("a check-host.net node can reach public addresses", arguments: [
        "1.1.1.1", "172.15.0.1", "172.32.0.1", "192.167.1.1", "100.63.0.1", "100.128.0.1", "8.8.4.9"
    ])
    func nodeCanReach(address: String) {
        #expect(CheckHostTraceroute.canReach(address))
    }

    // MARK: - A target that answers the first probe (#747)

    typealias Link = LinkFixtures

    /// The target answers the TTL-1 probe, as every reachable target does on a device that
    /// ignores `IP_TTL`.
    static let echo: TracerouteService.Probe = { target, _, _ in
        ICMPResponse(kind: .echoReply(sequence: 1), sourceIP: target, rtt: 4.2)
    }

    /// Traces `host` and returns its hops and the requests made of check-host.net.
    /// Unless told otherwise, TCP ignores the TTL as ICMP does: nothing real is ever connected to.
    static func trace(
        _ host: String, probe: @escaping TracerouteService.Probe, evidence: LinkEvidence, maxHops: Int = 3,
        remote: String = oneHop, tcpProbe: @escaping TracerouteService.TCPProbe = tcpReached
    ) async -> (hops: [TracerouteHop], requests: [String]) {
        let stub = StubCheckHost { _ in remote }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: probe, linkStanding: evidence.standing(of:), tcpProbe: tcpProbe, nameOf: { _ in nil }
        )
        var hops: [TracerouteHop] = []
        for await hop in await service.trace(host: host, maxHops: maxHops, timeout: 0.2) {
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
    static func expectNoRoute(_ trace: (hops: [TracerouteHop], requests: [String])) {
        #expect(trace.hops.map(\.hopNumber) == [1])
        #expect(trace.hops.first?.isTimeout == true)
        #expect(trace.hops.first?.ipAddress == nil)
        #expect(trace.hops.first?.times.isEmpty == true)
        #expect(trace.requests.isEmpty)
    }

    /// A target that may be local answered every TCP probe at TTL 1: it is shown with its
    /// times, as on main, and check-host.net is asked nothing. See ``tcpReached``.
    static func expectReachedOverTCP(_ trace: (hops: [TracerouteHop], requests: [String]), at target: String) {
        #expect(trace.hops.map(\.hopNumber) == [1])
        #expect(trace.hops.first?.ipAddress == target)
        #expect(trace.hops.first?.times == [3, 3, 3])
        #expect(trace.hops.first?.isTimeout == false)
        #expect(trace.requests.isEmpty)
    }

    @Test("a target in the Wi-Fi subnet, sent from Wi-Fi with no gateway on its route, is one hop")
    func connectedTargetIsOneHop() async {
        let trace = await Self.trace("192.168.1.40", probe: Self.echo, evidence: Link.evidence(from: Link.wifi))

        Self.expectOneHop(trace, at: "192.168.1.40")
    }

    /// 127.0.0.0/8 never leaves the device, so it needs no evidence.
    @Test("loopback is one hop with nothing known about the device's links")
    func loopbackNeedsNoEvidence() async {
        let nothing = LinkEvidence(interfaces: [], source: nil, gatewayRoutes: nil)

        await Self.expectOneHop(Self.trace("127.0.0.1", probe: Self.echo, evidence: nothing), at: "127.0.0.1")
    }

    /// The target answers the first probe only because this device ignored `IP_TTL`; it is
    /// off every link, so no route is claimed and nothing is asked of check-host.net.
    @Test("a private target beyond a router gets no route, and no remote request", arguments: [
        "192.168.2.40", "10.20.0.10", "172.16.4.1", "100.64.0.9", "169.254.10.20"
    ])
    func routedPrivateTargetIsNotOneHop(address: String) async {
        let evidence = LinkEvidence(interfaces: [Link.wifi], source: Link.wifi.address, gatewayRoutes: [Link.defaultRoute])

        #expect(evidence.standing(of: address) == .elsewhere)
        await Self.expectNoRoute(Self.trace(address, probe: Self.echo, evidence: evidence))
    }

    // MARK: - Tunnels (#747 rounds 2-3)

    /// A mesh VPN peer (100.102.2.70) is on none of this device's networks: no route.
    @Test("a mesh VPN peer that answers the first probe gets no route")
    func meshPeerIsNotOneHop() async {
        await Self.expectNoRoute(Self.trace("100.102.2.70", probe: Self.echo, evidence: Link.evidence(from: Link.meshTunnel)))
    }

    /// Inside the site VPN's own network, so they may be local: shown when TCP reaches them.
    @Test("a target in a site VPN's network is shown when TCP reaches it", arguments: ["10.20.0.10", "10.8.0.77"])
    func targetInATunnelsNetworkIsShown(address: String) async {
        let evidence = Link.evidence(from: Link.siteTunnel)

        #expect(!evidence.isOnLink(address))
        await Self.expectReachedOverTCP(Self.trace(address, probe: Self.echo, evidence: evidence), at: address)
    }

    @Test("a site VPN's server, the tunnel's far end, is one hop")
    func tunnelFarEndIsOneHop() async {
        await Self.expectOneHop(Self.trace("10.8.0.1", probe: Self.echo, evidence: Link.evidence(from: Link.siteTunnel)), at: "10.8.0.1")
    }

    // MARK: - The selected route must agree with the link (#747 round 3)

    static let noSocket: TracerouteService.Probe = { _, _, _ in nil }
    /// With no ICMP socket, on a device that ignores `IP_TTL` on TCP too: reached at any TTL.
    static let tcpReached: TracerouteService.TCPProbe = { _, _ in .connected(3) }

    /// A VPN's host route sends 192.168.1.40 into the tunnel although Wi-Fi's /24 covers it:
    /// the kernel sends from the tunnel's address, so the Wi-Fi subnet proves nothing.
    @Test("a Wi-Fi subnet address that a VPN host route takes into the tunnel is shown when TCP reaches it", arguments: [true, false])
    func vpnRouteOverridingTheSubnetIsNotOneHop(hasICMPSocket: Bool) async {
        let evidence = Link.evidence(from: Link.siteTunnel)

        #expect(!evidence.isOnLink("192.168.1.40"))
        await Self.expectReachedOverTCP(
            Self.trace("192.168.1.40", probe: hasICMPSocket ? Self.echo : Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached),
            at: "192.168.1.40"
        )
    }

    /// A host route sends 192.168.1.40 to a router on Wi-Fi itself: same interface, same
    /// subnet, but the target is behind that router.
    @Test("a Wi-Fi subnet address with a host route through a gateway on Wi-Fi is shown when TCP reaches it", arguments: [true, false])
    func gatewayRouteOnTheSameInterfaceIsNotOneHop(hasICMPSocket: Bool) async {
        let evidence = Link.evidence(from: Link.wifi, gatewayRoutes: [Link.defaultRoute, Link.hostRoute("192.168.1.40")])

        #expect(!evidence.isOnLink("192.168.1.40"))
        #expect(evidence.isOnLink("192.168.1.41"))
        await Self.expectReachedOverTCP(
            Self.trace("192.168.1.40", probe: hasICMPSocket ? Self.echo : Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached),
            at: "192.168.1.40"
        )
    }

    /// When the selected source or the routing table can't be read, the distance is unknown.
    /// An empty table is unreadable too: a sandbox can hide it (#747 round 4). The device
    /// answered all the same, so it is shown, as on main.
    @Test("without the selected source or any gateway route, a subnet address TCP reaches is shown", arguments: [
        ("no source", true), ("no source", false), ("no table", true), ("no table", false), ("empty table", true), ("empty table", false)
    ])
    func unreadableEvidenceIsUnknown(missing: String, hasICMPSocket: Bool) async {
        let evidence = switch missing {
        case "no source": Link.evidence(from: nil)
        case "no table": Link.evidence(from: Link.wifi, gatewayRoutes: nil)
        default: Link.evidence(from: Link.wifi, gatewayRoutes: [])
        }

        #expect(!evidence.isOnLink("192.168.1.40"))
        await Self.expectReachedOverTCP(
            Self.trace("192.168.1.40", probe: hasICMPSocket ? Self.echo : Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached),
            at: "192.168.1.40"
        )
    }

    // MARK: - No ICMP socket (#747 round 2)

    @Test("with no ICMP socket, a private target reached at TTL 1 over TCP gets no route")
    func tcpReachAtFirstHopIsNotARoute() async {
        let trace = await Self.trace("192.168.2.40", probe: Self.noSocket, evidence: Link.evidence(from: Link.wifi), tcpProbe: Self.tcpReached)

        Self.expectNoRoute(trace)
    }

    @Test("with no ICMP socket, a target in the Wi-Fi subnet reached at TTL 1 over TCP is one hop")
    func tcpReachOfAConnectedTargetIsOneHop() async {
        let trace = await Self.trace("192.168.1.40", probe: Self.noSocket, evidence: Link.evidence(from: Link.wifi)) { _, _ in .refused(3) }

        Self.expectOneHop(trace, at: "192.168.1.40")
    }

    /// A device that honours the TTL keeps its trace: silent routers, then the target.
    @Test("with no ICMP socket, a private target reached at TTL 3 over TCP is traced")
    func tcpTraceBeyondARouterIsKept() async {
        let trace = await Self.trace("10.20.0.10", probe: Self.noSocket, evidence: Link.evidence(from: Link.wifi)) { _, ttl in
            ttl < 3 ? .timeout : .connected(9)
        }

        #expect(trace.hops.map(\.ipAddress) == [nil, nil, "10.20.0.10"])
        #expect(trace.requests.isEmpty)
    }

    // MARK: - Stopping (#747)

    /// Holds a probe's answer until it is released (10 s at most).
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

    /// Waits for an event the test depends on, for 5 s at most, and records an issue when
    /// it never comes: a precondition that doesn't hold fails the test instead of hanging it.
    static func waitUntil(_ condition: @Sendable () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while await !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("the awaited event never came", sourceLocation: sourceLocation)
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    static func collect(_ stream: AsyncStream<TracerouteHop>) -> Task<[TracerouteHop], Never> {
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
        "192.168.1.40", "10.20.0.10", "8.8.4.9"
    ])
    func stoppingDuringThePeekShowsNoHops(address: String) async {
        let held = HeldPeek()
        let stub = StubCheckHost { _ in Self.oneHop }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: { target, _, _ in await held.answer(ICMPResponse(kind: .echoReply(sequence: 1), sourceIP: target, rtt: 4.2)) },
            linkStanding: Link.evidence(from: Link.wifi).standing(of:), tcpProbe: Self.tcpReached, nameOf: { _ in nil }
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
            probe: Self.echo, linkStanding: { _ in .elsewhere }, tcpProbe: { _, _ in .timeout }, nameOf: { _ in nil }
        )

        let collected = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 2, timeout: 0.2))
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

        #expect(await checkHost.hops(to: "8.8.4.9") { true } == nil)
        #expect(stub.polls == 1)
    }

    @Test("times given as numbers are read like times given as strings")
    func numericTimesAreRead() {
        let body = #"{"ir1.node.check-host.net":[[[{"host":"8.8.4.1","query_times":[1.5,"2.25",null,3]}]]]}"#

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
}

// MARK: - Round 4 (#747)

extension CheckHostTracerouteTests {

    /// A probe whose first answer is lost: a timeout, then the target's echo every time.
    private static func lostThenEcho() -> TracerouteService.Probe {
        let calls = Mutex(0)
        return { target, _, _ in
            let call = calls.withLock { count in
                count += 1
                return count
            }
            return ICMPResponse(kind: call == 1 ? .timeout : .echoReply(sequence: 1), sourceIP: call == 1 ? nil : target, rtt: 4.2)
        }
    }

    /// On a device that ignores `IP_TTL`, the first probe is lost and the trace's own TTL-1
    /// probe reaches the target. That answer is no more proof than the first would have been.
    @Test("a routed private target that answers TTL 1 after a lost first probe gets no route")
    func lostProbeThenEchoIsNotOneHop() async {
        await Self.expectNoRoute(Self.trace("192.168.2.40", probe: Self.lostThenEcho(), evidence: Link.evidence(from: Link.wifi)))
    }

    @Test("an on-link target that answers TTL 1 after a lost first probe is one hop")
    func lostProbeThenEchoOfAnOnLinkTargetIsOneHop() async {
        let trace = await Self.trace("192.168.1.40", probe: Self.lostThenEcho(), evidence: Link.evidence(from: Link.wifi))

        Self.expectOneHop(trace, at: "192.168.1.40")
    }

    /// Routers that answer, or stay silent, before the target: the ICMP trace is kept.
    @Test("a trace through routers to a target at TTL 3 is kept", arguments: [true, false])
    func multiHopICMPTraceIsKept(routersAnswer: Bool) async {
        let probe: TracerouteService.Probe = { target, ttl, _ in
            if ttl == 3 {
                return ICMPResponse(kind: .echoReply(sequence: 1), sourceIP: target, rtt: 9)
            }
            let router = "10.0.\(ttl).1"
            return routersAnswer
                ? ICMPResponse(kind: .timeExceeded(routerIP: router, originalSequence: 1), sourceIP: router, rtt: 2)
                : ICMPResponse(kind: .timeout, sourceIP: nil, rtt: 0)
        }

        let trace = await Self.trace("10.20.0.10", probe: probe, evidence: Link.evidence(from: Link.wifi))

        #expect(trace.hops.map(\.ipAddress) == (routersAnswer ? ["10.0.1.1", "10.0.2.1", "10.20.0.10"] : [nil, nil, "10.20.0.10"]))
        #expect(trace.requests.isEmpty)
    }

    /// Wi-Fi and a point-to-point VPN carry the same address: the selected source doesn't
    /// say which one sends, whatever order they are listed in.
    @Test("a source address two interfaces share proves nothing, and the target is shown when TCP reaches it", arguments: [
        (true, true), (true, false), (false, true), (false, false)
    ])
    func sharedSourceAddressIsUnknown(wifiFirst: Bool, hasICMPSocket: Bool) async {
        let tunnel = InterfaceAddress(address: Link.wifi.address, netmask: .max, peer: Link.address("10.8.0.1"), isPointToPoint: true)
        let evidence = LinkEvidence(
            interfaces: wifiFirst ? [Link.wifi, tunnel] : [tunnel, Link.wifi], source: Link.wifi.address, gatewayRoutes: [Link.defaultRoute]
        )

        #expect(!evidence.isOnLink("192.168.1.40"))
        await Self.expectReachedOverTCP(
            Self.trace("192.168.1.40", probe: hasICMPSocket ? Self.echo : Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached),
            at: "192.168.1.40"
        )
    }

    /// A network that uses public addresses: its own subnet is still traced from here (#726).
    @Test("with no ICMP socket, an on-link public target is traced locally and check-host.net is not asked")
    func onLinkPublicTargetStaysLocal() async {
        let lan = InterfaceAddress(address: Link.address("8.8.4.20"), netmask: 0xFFFF_FF00)
        let evidence = LinkEvidence(interfaces: [lan], source: lan.address, gatewayRoutes: [Link.defaultRoute])

        let trace = await Self.trace("8.8.4.9", probe: Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached)

        Self.expectOneHop(trace, at: "8.8.4.9")
    }

    /// A remote route of five hops.
    private static let fiveHops = #"{"ir1.node.check-host.net":[["#
        + (1 ... 5).map { #"[{"host":"8.8.4.\#($0)","query_times":["1.5"]}]"# }.joined(separator: ",") + "]]}"

    @Test("a remote route is cut at the hop limit asked for", arguments: [(3, 3), (5, 5), (8, 5)])
    func remoteRouteHonoursMaxHops(maxHops: Int, shown: Int) async {
        let trace = await Self.trace(
            "8.8.4.9", probe: Self.echo, evidence: Link.evidence(from: Link.wifi), maxHops: maxHops, remote: Self.fiveHops
        )

        #expect(trace.hops.map(\.hopNumber) == Array(1 ... shown))
    }
}

// MARK: - Round 5 (#747): a poll that isn't a result

extension CheckHostTracerouteTests {

    /// Only a node that is still null is worth waiting for. An error page, a wrong shape or an
    /// error status will not turn into a route, so the wait ends at once and the fallback runs.
    @Test("a poll that can't be a result ends the wait at the first poll", arguments: [
        ("<html><body>502 Bad Gateway</body></html>", 200), ("[]", 200), ("{}", 200), ("\"busy\"", 200),
        (#"{"ir1.node.check-host.net":null}"#, 503), (#"{"ir1.node.check-host.net":null}"#, 404)
    ])
    func unreadablePollEndsTheWait(body: String, status: Int) async {
        let stub = StubCheckHost(pollStatus: status) { _ in body }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1))

        let hops = await checkHost.hops(to: "8.8.4.9") { true }

        #expect(hops == nil)
        #expect(stub.polls == 1)
    }

    @Test("a node that is null, then ready, is waited for")
    func nullThenReadyIsReturned() async {
        let stub = StubCheckHost { poll in poll < 3 ? Self.pending : Self.oneHop }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1))

        let hops = await checkHost.hops(to: "8.8.4.9") { true }

        #expect(hops?.map(\.ipAddress) == ["8.8.4.1"])
        #expect(stub.polls == 3)
    }
}

// MARK: - Round 5 (#747): unknown is not permission to ask a remote node

extension CheckHostTracerouteTests {

    /// A network numbered with public addresses: this device is 8.8.4.20/24.
    private static let publicLAN = InterfaceAddress(address: Link.address("8.8.4.20"), netmask: 0xFFFF_FF00)

    /// The ways the proof of one hop can be missing for a target in that network.
    private static func unproven(_ missing: String) -> LinkEvidence {
        let tunnel = InterfaceAddress(address: publicLAN.address, netmask: .max, peer: Link.address("10.8.0.1"), isPointToPoint: true)
        switch missing {
        case "no table": return LinkEvidence(interfaces: [publicLAN], source: publicLAN.address, gatewayRoutes: nil)
        case "empty table": return LinkEvidence(interfaces: [publicLAN], source: publicLAN.address, gatewayRoutes: [])
        case "no source": return LinkEvidence(interfaces: [publicLAN], source: nil, gatewayRoutes: [Link.defaultRoute])
        case "shared source": return LinkEvidence(interfaces: [tunnel, publicLAN], source: publicLAN.address, gatewayRoutes: [Link.defaultRoute])
        case "unreadable table": return LinkEvidence(
                interfaces: [publicLAN], source: publicLAN.address,
                gatewayRoutes: NetworkUtilities.parseGatewayRoutes(Link.defaultMessage + Link.shortenedGatewayMessage)
            )
        default: return LinkEvidence(interfaces: [], source: nil, gatewayRoutes: nil)
        }
    }

    private static func probe(_ path: String) -> TracerouteService.Probe {
        switch path {
        case "echo": echo
        case "lost then echo": lostThenEcho()
        default: noSocket
        }
    }

    /// The target is in this device's own public-numbered network, but nothing proves it one
    /// hop away. It is shown when TCP reaches it, and check-host.net is not told about it.
    @Test("a public target in this device's own network is never sent to check-host.net without proof", arguments: [
        "no table", "empty table", "no source", "shared source", "unreadable table", "no interfaces"
    ], ["echo", "lost then echo", "no socket"])
    func possiblyLocalPublicTargetStaysHere(missing: String, path: String) async {
        let trace = await Self.trace("8.8.4.40", probe: Self.probe(path), evidence: Self.unproven(missing), tcpProbe: Self.tcpReached)

        Self.expectReachedOverTCP(trace, at: "8.8.4.40")
    }

    /// A public target on none of this device's networks still goes to the remote node when
    /// the selected source is unknown: it can't be local.
    @Test("a public target outside every local network is still handed to check-host.net")
    func distantPublicTargetStillGoesRemote() async {
        let evidence = LinkEvidence(interfaces: [Link.wifi], source: nil, gatewayRoutes: nil)

        let trace = await Self.trace("8.8.4.9", probe: Self.noSocket, evidence: evidence, tcpProbe: { _, _ in .timeout })

        #expect(trace.hops.map(\.ipAddress) == ["8.8.4.1"])
        #expect(trace.requests.isEmpty == false)
    }

    /// The shortened-gateway record hides a /25 gateway route; read loosely, 192.168.1.140
    /// would pass for one hop on Wi-Fi's /24.
    @Test("a dump with a cut-short gateway field proves nothing: the target is shown if TCP reaches it", arguments: [true, false], [AF_INET, AF_LINK])
    func shortenedGatewayFieldProvesNothing(hasICMPSocket: Bool, family: Int32) async {
        var shortened = Link.shortenedGatewayMessage
        shortened[NetworkUtilities.routeMessageHeaderSize + 17] = UInt8(family)
        let routes = NetworkUtilities.parseGatewayRoutes(Link.defaultMessage + shortened)
        let evidence = Link.evidence(from: Link.wifi, gatewayRoutes: routes)

        #expect(routes == nil)
        #expect(!evidence.isOnLink("192.168.1.140"))
        await Self.expectReachedOverTCP(
            Self.trace("192.168.1.140", probe: hasICMPSocket ? Self.echo : Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached),
            at: "192.168.1.140"
        )
    }

    @Test("an error status on the request for a trace ends it without a poll")
    func refusedSubmitIsNoRoute() async {
        let stub = StubCheckHost(submitStatus: 503) { _ in Self.oneHop }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollAttempts: 3, pollSpacing: .milliseconds(1))

        #expect(await checkHost.hops(to: "8.8.4.9") { true } == nil)
        #expect(stub.polls == 0)
    }

    /// The cancelled trace must not take the next one down with it (the stop-then-restart
    /// race itself is #751; this is the consumer going away).
    @Test("a trace started after another's consumer was cancelled still gets its route")
    func traceAfterACancelledOneCompletes() async {
        let stub = StubCheckHost { poll in poll < 3 ? Self.pending : Self.oneHop }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollAttempts: 200, pollSpacing: .milliseconds(20)),
            probe: Self.echo, linkStanding: { _ in .elsewhere }, tcpProbe: { _, _ in .timeout }, nameOf: { _ in nil }
        )
        let first = Task {
            for await _ in await service.trace(host: "8.8.4.9", maxHops: 2, timeout: 0.2) {}
        }
        await Self.waitUntil { stub.polls >= 1 }
        first.cancel()
        await first.value

        let second = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 2, timeout: 0.2)).value

        #expect(second.map(\.ipAddress) == ["8.8.4.1"])
    }

    /// A view that goes away cancels only its own task; nobody calls `stop()`.
    @Test("cancelling the task that reads the hops ends the remote wait")
    func cancellingTheConsumerEndsTheWait() async {
        let stub = StubCheckHost { _ in Self.pending }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollAttempts: 200, pollSpacing: .milliseconds(20)),
            probe: Self.echo, linkStanding: { _ in .elsewhere }, tcpProbe: { _, _ in .timeout }, nameOf: { _ in nil }
        )
        let consumer = Task {
            for await _ in await service.trace(host: "8.8.4.9", maxHops: 2, timeout: 0.2) {}
        }
        await Self.waitUntil { stub.polls >= 2 }

        consumer.cancel()
        let pollsAtCancel = stub.polls
        await consumer.value
        await Self.waitUntil { await !service.isRunning }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(await service.isRunning == false)
        #expect(stub.polls <= pollsAtCancel + 1)
    }
}

// MARK: - Scope cut (#726)

extension CheckHostTracerouteTests {

    /// The path of the Stop button, at both moments of the remote wait: while a poll is held
    /// open (for 4 s), and between polls (the next one 30 s away).
    @Test("stop() ends the remote wait promptly", arguments: [true, false])
    func stopEndsTheRemoteWait(pollIsHeldOpen: Bool) async {
        let stub = StubCheckHost(pollDelay: pollIsHeldOpen ? 4 : 0) { _ in Self.pending }
        defer { stub.release() }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollAttempts: 3, pollSpacing: .seconds(30)),
            probe: Self.echo, linkStanding: { _ in .elsewhere }, tcpProbe: { _, _ in .timeout }, nameOf: { _ in nil }
        )
        let consumer = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 2, timeout: 0.2))
        await Self.waitUntil { stub.polls >= 1 }
        if !pollIsHeldOpen {
            // Time for the first poll's answer to be read and the pause after it to begin.
            try? await Task.sleep(for: .milliseconds(200))
        }
        #expect(stub.polls == 1)
        #expect(await service.isRunning)
        let stopped = ContinuousClock.now

        await service.stop()

        #expect(await consumer.value.isEmpty)
        #expect(ContinuousClock.now - stopped < .milliseconds(2500))
        #expect(stub.polls == 1)
    }

    /// A TTL-1 probe that nothing answers is still sent from whatever network the device is on
    /// then. Here the target is not on that network's link; the echo comes after the device is
    /// back. It proves nothing, so the hop shown is TCP's.
    @Test("an unanswered TTL-1 probe on a network where the target isn't on-link still counts against one hop")
    func unansweredTTL1ProbeIsWeighed() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let calls = Mutex(0)
        let standing = Mutex(NetworkUtilities.LinkStanding.onLink)
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: { target, _, _ in
                // The peek and the trace's first TTL-1 probe are lost, the second is answered.
                let call = calls.withLock { count in
                    count += 1
                    return count
                }
                standing.withLock { $0 = call == 2 ? .elsewhere : .onLink }
                return ICMPResponse(kind: call < 3 ? .timeout : .echoReply(sequence: 1), sourceIP: call < 3 ? nil : target, rtt: 4.2)
            },
            linkStanding: { _ in standing.withLock { $0 } }, tcpProbe: Self.tcpReached, nameOf: { _ in nil }
        )

        let hops = await Self.collect(service.trace(host: "192.168.1.40", maxHops: 3, timeout: 0.2)).value

        #expect(stub.requests.isEmpty)
        Self.expectReachedOverTCP((hops, stub.requests), at: "192.168.1.40")
    }

    @Test("a time that isn't a duration is not shown", arguments: [#""-1.5""#, "-2", #""nan""#, #""inf""#, "true", "false"])
    func impossibleTimeIsDropped(time: String) throws {
        let body = #"{"n":[[[{"host":"8.8.4.1","query_times":["0",\#(time),"1.5"]}]]]}"#
        let result = CheckHostTraceroute.parseResult(Data(body.utf8))
        guard case .hops(let hops) = result else {
            Issue.record("Expected hops, got \(result)")
            return
        }

        #expect(hops.first?.times == [0, 1.5])
    }
}
