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

    /// A VPN carries all traffic, and no interface's own network holds the target. As on main,
    /// check-host.net traces it. Whether it should while a VPN is up is still to be decided.
    @Test("with a VPN carrying all traffic, a public target still goes to check-host.net", arguments: [true, false])
    func publicTargetOverAVPNGoesRemote(hasICMPSocket: Bool) async {
        for tunnel in [Link.siteTunnel, Link.meshTunnel] {
            let trace = await Self.trace("8.8.4.9", probe: hasICMPSocket ? Self.echo : Self.noSocket, evidence: Link.evidence(from: tunnel))

            #expect(trace.hops.map(\.ipAddress) == ["8.8.4.1"])
            #expect(!trace.requests.isEmpty)
        }
    }

    // MARK: An echo that proves nothing: the trace goes on over TCP

    /// Reached at TTL 2: TCP keeps to the TTL that the ICMP probe ignored.
    private static let tcpReachedAtTwo: TracerouteService.TCPProbe = { _, ttl in ttl < 2 ? .timeout : .connected(9) }

    /// A private target behind a router, and a public one that may be on this device's network:
    /// neither is for a remote node, and neither is claimed as hop 1.
    @Test("a target whose first echo proves nothing is traced over TCP, with no remote request", arguments: ["10.20.0.10", "8.8.4.40"])
    func unprovenFirstEchoIsTracedOverTCP(target: String) async {
        let publicLAN = InterfaceAddress(address: Link.address("8.8.4.20"), netmask: 0xFFFF_FF00)
        let evidence = LinkEvidence(interfaces: [Link.wifi, publicLAN], source: Link.wifi.address, gatewayRoutes: [Link.defaultRoute])

        let trace = await Self.trace(target, probe: Self.echo, evidence: evidence, tcpProbe: Self.tcpReachedAtTwo)

        #expect(trace.hops.map(\.ipAddress) == [nil, target])
        #expect(trace.requests.isEmpty)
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
    /// target here. It is still shown as reached, as on main.
    @Test("a private, link-local, loopback or carrier-NAT target is never sent to check-host.net, on any path", arguments: [
        "10.20.0.10", "172.16.4.1", "192.168.2.40", "169.254.10.20", "127.0.0.1", "127.8.0.1", "100.64.0.9", "100.127.255.254"
    ], ["no ICMP socket", "first echo", "retry echo", "no ICMP socket, routers before the target"])
    func privateTargetIsNeverSent(target: String, path: String) async {
        let evidence = LinkEvidence(interfaces: [Link.wifi], source: Link.wifi.address, gatewayRoutes: [Link.defaultRoute])
        let isBehindRouters = path == "no ICMP socket, routers before the target"

        let trace = await Self.trace(
            target, probe: Self.probe(path), evidence: evidence, tcpProbe: isBehindRouters ? Self.tcpReachedAtTwo : Self.tcpReached
        )

        #expect(trace.requests.isEmpty)
        #expect(trace.hops.map(\.ipAddress) == (isBehindRouters ? [nil, target] : [target]))
    }

    // MARK: What answers once a local trace has begun is shown, as on main

    /// The routing table is hidden, the first probe is lost, a TTL-1 retry is answered, and
    /// the device filters TCP on port 443. The echo is all there is, and it is shown.
    @Test("a neighbour that answers only a retry, and filters TCP, is shown")
    func retryEchoOfANeighbourIsShown() async {
        let evidence = Link.evidence(from: Link.wifi, gatewayRoutes: nil)

        #expect(evidence.standing(of: "192.168.1.40") == .possiblyLocal)
        let trace = await Self.trace("192.168.1.40", probe: Self.lostThenEcho(), evidence: evidence, tcpProbe: { _, _ in .timeout })

        #expect(trace.hops.map(\.ipAddress) == ["192.168.1.40"])
        #expect(trace.hops.map(\.times) == [[4.2]])
        #expect(trace.requests.isEmpty)
    }

    /// A host route on Wi-Fi itself reaches a private device outside Wi-Fi's own network.
    /// With no ICMP socket, TCP reaches it at TTL 1.
    @Test("with no ICMP socket, a private device on a host route outside every network is shown when TCP reaches it")
    func hostRoutedNeighbourIsShown() async {
        let peer = "10.99.0.7"
        let evidence = LinkEvidence(
            interfaces: [Link.wifi], source: Link.wifi.address, gatewayRoutes: [Link.defaultRoute],
            connectedRoutes: [NetworkUtilities.GatewayRoute(destination: Link.address(peer), netmask: .max)]
        )

        #expect(evidence.standing(of: peer) == .elsewhere)
        let trace = await Self.trace(peer, probe: Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached)

        Self.expectReachedOverTCP(trace, at: peer)
    }

    /// On a device that ignores `IP_TTL`, an echo to a retry shows a distant target as hop 1, as
    /// on main. Once the ICMP trace has begun, whatever the first probe came to, the target
    /// is not sent to check-host.net: main never asked from there either.
    @Test("a public target that answers TTL 1 only on a retry is shown, and not sent to check-host.net", arguments: ["timeout", "error", "router"])
    func retryEchoOfADistantTargetIsShown(firstProbe: String) async {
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
        await Self.expectOneHop(Self.trace("8.8.4.9", probe: probe, evidence: evidence), at: "8.8.4.9")
    }

    /// Three silent hops, then one that answers. Under a limit of three the remote route has
    /// no answer to show, though the target is three hops from this device.
    @Test("a remote route whose first answer is past the hop limit is no route, and the TCP fallback runs")
    func firstAnswerPastTheLimitFallsBack() async {
        let trace = await Self.trace(
            "8.8.4.9", probe: Self.noSocket, evidence: Link.evidence(from: Link.wifi), maxHops: 3,
            remote: #"{"ir1.node.check-host.net":[[[{}],[{}],[{}],[{"host":"8.8.4.4","query_times":["1.5"]}]]]}"#,
            tcpProbe: { _, ttl in ttl < 3 ? .timeout : .connected(9) }
        )

        #expect(!trace.requests.isEmpty)
        #expect(trace.hops.map(\.hopNumber) == [1, 2, 3])
        #expect(trace.hops.map(\.ipAddress) == [nil, nil, "8.8.4.9"])
    }

    // MARK: A remote route that comes after main would have gone over to TCP

    private static let routerOnly = #"{"ir1.node.check-host.net":[[[{"host":"8.8.4.1","query_times":["1.5"]}]]]}"#
    private static func route(endingAt last: String) -> String {
        #"{"ir1.node.check-host.net":[[[{"host":"8.8.4.1","query_times":["1.5"]}],[{"host":"\#(last)","query_times":["2.5"]}]]]}"#
    }

    /// `remote` is ready at the `readyAt`th poll, and TCP reaches the target at TTL 2.
    private static func trace(
        _ host: String = "8.8.4.9", probe: @escaping TracerouteService.Probe = noSocket, maxHops: Int = 3, remote: String, readyAt: Int
    ) async -> (hops: [TracerouteHop], requests: [String]) {
        let stub = StubCheckHost { poll in poll < readyAt ? pending : remote }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: probe, linkStanding: Link.evidence(from: Link.wifi).standing(of:), tcpProbe: tcpReachedAtTwo, nameOf: { _ in nil },
            resolve: { _ in ["8.8.4.9"] }
        )
        let hops = await collect(service.trace(host: host, maxHops: maxHops, timeout: 0.2)).value
        return (hops, stub.requests)
    }

    /// Main asked for the result 10 times, then went over to TCP and showed the target.
    @Test("a remote route that is ready after main's 10 polls and stops short of the target gives way to TCP", arguments: [11, 14, 24], [true, false])
    func latePartialRouteGivesWayToTCP(readyAt: Int, hasICMPSocket: Bool) async {
        let trace = await Self.trace(probe: hasICMPSocket ? Self.echo : Self.noSocket, remote: Self.routerOnly, readyAt: readyAt)

        #expect(trace.hops.map(\.ipAddress) == [nil, "8.8.4.9"])
        // The request for a trace and the polls for it: TCP asks check-host.net nothing.
        #expect(trace.requests.count == 1 + readyAt)
    }

    /// Within main's 10 polls, main showed what came and tried no TCP.
    @Test("a remote route that is ready within main's 10 polls is shown, though it stops short of the target", arguments: [1, 10])
    func promptPartialRouteIsShown(readyAt: Int) async {
        let trace = await Self.trace(remote: Self.routerOnly, readyAt: readyAt)

        #expect(trace.hops.map(\.ipAddress) == ["8.8.4.1"])
    }

    @Test("a late remote route that reaches the target, by address or by the name typed, is shown", arguments: ["8.8.4.9", "Example.test"])
    func lateFullRouteIsShown(last: String) async {
        let trace = await Self.trace("example.test", remote: Self.route(endingAt: last), readyAt: 14)

        #expect(trace.hops.map { $0.ipAddress ?? $0.hostname } == ["8.8.4.1", last])
    }

    /// The target is in the remote route, but past the limit, so it wouldn't be shown.
    @Test("a late remote route that reaches the target only past the hop limit gives way to TCP")
    func lateRouteCutBeforeTheTargetGivesWayToTCP() async {
        let remote = #"{"ir1.node.check-host.net":[["#
            + ["8.8.4.1", "8.8.4.2", "8.8.4.9"].map { #"[{"host":"\#($0)","query_times":["1.5"]}]"# }.joined(separator: ",") + "]]}"

        let trace = await Self.trace(maxHops: 2, remote: remote, readyAt: 14)

        #expect(trace.hops.map(\.ipAddress) == [nil, "8.8.4.9"])
    }
}
