import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore

// MARK: - The route this device would use (#747): no router on the network, a VPN,
// an echo that proves nothing, what is never sent, and a remote route longer than the limit

extension CheckHostTracerouteTests {

    /// An isolated Wi-Fi or Ethernet network: the routing table was read, lists the link's own
    /// route, and has no route through a gateway.
    @Test("on a network with no router, a target that answers the first probe is one hop", arguments: ["192.168.1.40", "8.8.4.40"])
    func routerlessNeighbourIsOneHop(target: String) async {
        let link = InterfaceAddress(address: Link.address(target) & 0xFFFF_FF00 | 20, netmask: 0xFFFF_FF00)
        let evidence = LinkEvidence(
            interfaces: [link], source: link.address, gatewayRoutes: [],
            connectedRoutes: [NetworkUtilities.GatewayRoute(destination: link.address & link.netmask, netmask: link.netmask)]
        )

        let trace = await Self.trace(target, probe: Self.echo, evidence: evidence, tcpProbe: Self.tcpReached)

        #expect(trace.hops.map(\.ipAddress) == [target])
        #expect(trace.hops.first?.isTimeout == false)
        #expect(trace.requests.isEmpty)
    }

    /// A VPN carries all traffic, and no interface's own network holds the target. The app
    /// doesn't try to recognize a VPN: nothing goes out without the tap (#811).
    @Test("with a VPN carrying all traffic, a public target goes to check-host.net only after the tap", arguments: [true, false])
    func publicTargetOverAVPNGoesRemote(hasICMPSocket: Bool) async {
        for tunnel in [Link.siteTunnel, Link.meshTunnel] {
            let trace = await Self.trace("8.8.4.9", probe: hasICMPSocket ? Self.echo : Self.noSocket, evidence: Link.evidence(from: tunnel))

            #expect(trace.report.offer != nil)
            #expect(trace.answer.hops?.map(\.ipAddress) == ["8.8.4.1"])
        }
    }

    // MARK: An echo that proves nothing

    /// A private target behind a router, and a public one that may be on this device's network:
    /// neither is for a remote node, and neither is claimed as hop 1.
    @Test("a target whose first echo proves nothing is only shown as reachable", arguments: ["10.20.0.10", "8.8.4.40"])
    func unprovenFirstEchoIsNoHop(target: String) async {
        let publicLAN = InterfaceAddress(address: Link.address("8.8.4.20"), netmask: 0xFFFF_FF00)
        let evidence = LinkEvidence(interfaces: [Link.wifi, publicLAN], source: Link.wifi.address, gatewayRoutes: [Link.defaultRoute])

        let trace = await Self.trace(target, probe: Self.echo, evidence: evidence, tcpProbe: Self.tcpReached)

        Self.expectOnlyReachable(trace)
    }

    // MARK: Never sent, on any path

    private static func probe(_ path: String) -> TracerouteService.Probe {
        switch path {
        case "first echo": echo
        case "retry echo": lostThenEcho()
        default: noSocket
        }
    }

    /// Wi-Fi is this device's only network, so nothing but the address itself keeps the
    /// target here. It is still shown: this device itself as one hop, any other as reachable.
    @Test("a private, link-local, loopback or carrier-NAT target is never sent to check-host.net, on any path", arguments: [
        "10.20.0.10", "172.16.4.1", "192.168.2.40", "169.254.10.20", "127.0.0.1", "127.8.0.1", "100.64.0.9", "100.127.255.254"
    ], ["no ICMP socket", "first echo", "retry echo"])
    func privateTargetIsNeverSent(target: String, path: String) async {
        let evidence = LinkEvidence(interfaces: [Link.wifi], source: Link.wifi.address, gatewayRoutes: [Link.defaultRoute])

        let trace = await Self.trace(target, probe: Self.probe(path), evidence: evidence)

        if target.hasPrefix("127.") {
            Self.expectOneHop(trace, at: target)
        } else {
            Self.expectOnlyReachable(trace)
        }
    }

    // MARK: What answers only once a trace has begun (#815)

    /// The routing table is hidden, the first probe is lost, a TTL-1 retry is answered, and
    /// the device filters TCP on port 443. The echo is all there is: it says reachable, not how far.
    @Test("a neighbour that answers only a retry, and filters TCP, is only shown as reachable")
    func retryEchoOfANeighbourIsNoHop() async {
        let evidence = Link.evidence(from: Link.wifi, gatewayRoutes: nil)

        #expect(evidence.standing(of: "192.168.1.40") == .possiblyLocal)
        let trace = await Self.trace("192.168.1.40", probe: Self.lostThenEcho(), evidence: evidence, tcpProbe: { _ in .timeout })

        Self.expectOnlyReachable(trace)
    }

    /// A host route on Wi-Fi itself reaches a private device outside Wi-Fi's own network.
    @Test("with no ICMP socket, a private device on a host route outside every network is only shown as reachable")
    func hostRoutedNeighbourIsShown() async {
        let peer = "10.99.0.7"
        let evidence = LinkEvidence(
            interfaces: [Link.wifi], source: Link.wifi.address, gatewayRoutes: [Link.defaultRoute],
            connectedRoutes: [NetworkUtilities.GatewayRoute(destination: Link.address(peer), netmask: .max)]
        )

        #expect(evidence.standing(of: peer) == .elsewhere)
        let trace = await Self.trace(peer, probe: Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached)

        Self.expectOnlyReachable(trace)
    }

    /// On a device that ignores `IP_TTL`, an echo to a retry comes from a distant target too, so it is no
    /// hop 1, whatever the first probe came to. It is on none of this device's networks: the button is offered.
    @Test("a public target that answers TTL 1 only on a retry is reachable, and goes to check-host.net after the tap",
          arguments: ["timeout", "error", "router"])
    func retryEchoOfADistantTargetIsNoHop(firstProbe: String) async {
        let first = switch firstProbe {
        case "timeout": ICMPResponse(kind: .timeout, sourceIP: nil, rtt: 0)
        case "error": ICMPResponse(kind: .error, sourceIP: nil, rtt: 0)
        default: ICMPResponse(kind: .timeExceeded(routerIP: "192.168.1.1", originalSequence: 1), sourceIP: "192.168.1.1", rtt: 1)
        }
        let isFirst = Mutex(true)
        let probe: TracerouteService.Probe = { target, ttl, timeout in
            let answersFirst = isFirst.withLock { isFirst in
                defer { isFirst = false }
                return isFirst
            }
            return answersFirst ? first : await Self.echo(target, ttl, timeout)
        }
        let evidence = Link.evidence(from: Link.wifi)

        #expect(evidence.standing(of: "8.8.4.9") == .elsewhere)
        let trace = await Self.trace("8.8.4.9", probe: probe, evidence: evidence)
        #expect(trace.hops.isEmpty)
        #expect(trace.report.texts.last == "8.8.4.9 is reachable. It answered in 4 ms.")
        #expect(trace.report.offer != nil)
        #expect(trace.answer.hops?.map(\.ipAddress) == ["8.8.4.1"])
    }

    /// Three silent hops, then one that answers: under a limit of three the remote route has no answer to show.
    @Test("a remote route whose first answer is past the hop limit has only silent hops, and says that it was cut")
    func firstAnswerPastTheLimitIsCut() async {
        let trace = await Self.trace(
            "8.8.4.9", probe: Self.noSocket, evidence: Link.evidence(from: Link.wifi), maxHops: 3,
            remote: #"{"ir1.node.check-host.net":[[[{}],[{}],[{}],[{"host":"8.8.4.4","query_times":["1.5"]}]]]}"#
        )

        #expect(!trace.requests.isEmpty)
        guard case .route(let hops, _, .hopLimit(3)) = trace.answer else {
            Issue.record("not cut at the limit")
            return
        }
        #expect(hops.count == 3 && hops.allSatisfy(\.isTimeout))
    }

    /// Nothing waits behind the request any more, so what comes is shown, however late and however short.
    @Test("a remote route that stops short of the target is shown, also when it is late", arguments: [1, 10, 11, 24])
    func partialRouteIsShown(readyAt: Int) async {
        let stub = StubCheckHost { poll in poll < readyAt ? Self.pending : Self.oneHop }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1))

        #expect(await checkHost.route(to: "8.8.4.9") { true }?.hops.map(\.ipAddress) == ["8.8.4.1"])
        #expect(stub.requests.count == 1 + readyAt)
    }

    // MARK: A redirect from check-host.net (#1169)

    /// Asks for a route. The `redirected`th request is sent on to another server, where every request gets a valid answer, too.
    private static func route(redirected: Int, status: Int) async -> (asked: [String?], addresses: [String?]?) {
        let asked = Mutex<[String?]>([])
        let session = MockURLProtocol.makeSession { request in
            let url = try #require(request.url)
            asked.withLock { $0.append(url.host()) }
            let isRedirected = asked.withLock { $0.count } == redirected
            let elsewhere = ["Location": url.absoluteString.replacing("check-host.net", with: "elsewhere.example")]
            let response = HTTPURLResponse(
                url: url, statusCode: isRedirected ? status : 200, httpVersion: nil, headerFields: isRedirected ? elsewhere : nil
            )
            let answer = url.path().contains("check-result") ? Self.oneHop : #"{"request_id":"r1","nodes":{"ir1.node.check-host.net":[]}}"#
            return try (#require(response), Data((isRedirected ? "" : answer).utf8))
        }
        let route = await CheckHostTraceroute(session: session, pollSpacing: .milliseconds(1)).route(to: "files.example", isRunning: { true })
        return (asked.withLock { $0 }, route?.hops.map(\.ipAddress))
    }

    @Test("a redirect of the request that names the host ends it: no other server is asked", arguments: [301, 302, 307, 308])
    func redirectedHostIsNotSentOn(status: Int) async {
        let route = await Self.route(redirected: 1, status: status)

        #expect(route.asked == ["check-host.net"])
        #expect(route.addresses == nil)
    }

    @Test("a redirect of a request for the result isn't followed, and check-host.net is asked again", arguments: [301, 302, 307, 308])
    func redirectedResultIsAskedForAgain(status: Int) async {
        let route = await Self.route(redirected: 2, status: status)

        #expect(route.asked == ["check-host.net", "check-host.net", "check-host.net"])
        #expect(route.addresses == ["8.8.4.1"])
    }
}
