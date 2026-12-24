import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore

// MARK: - The route this device would use (#747): no router on the network, a VPN,
// an echo that proves nothing, and a remote route longer than the limit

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

    /// Once the ICMP trace has begun, whatever the first probe came to, the target stays here:
    /// main never asked check-host.net from there either.
    @Test("a public target that answers TTL 1 only on a retry is not sent to check-host.net", arguments: ["timeout", "error", "router"])
    func echoOnARetryStaysHere(firstProbe: String) async {
        let first = switch firstProbe {
        case "timeout": ICMPResponse(kind: .timeout, sourceIP: nil, rtt: 0)
        case "error": ICMPResponse(kind: .error, sourceIP: nil, rtt: 0)
        default: ICMPResponse(kind: .timeExceeded(routerIP: "192.168.1.1", originalSequence: 1), sourceIP: "192.168.1.1", rtt: 1)
        }
        func probe() -> TracerouteService.Probe {
            let isFirst = Mutex(true)
            return { target, ttl, timeout in
                let answersFirst = isFirst.withLock { isFirst in
                    defer { isFirst = false }
                    return isFirst
                }
                return answersFirst ? first : await Self.echo(target, ttl, timeout)
            }
        }
        let evidence = Link.evidence(from: Link.wifi)

        #expect(evidence.standing(of: "8.8.4.9") == .elsewhere)
        await Self.expectNoRoute(Self.trace("8.8.4.9", probe: probe(), evidence: evidence, tcpProbe: Self.tcpReached))

        // TCP keeps to the TTL, so the route it finds is shown.
        let recovered = await Self.trace("8.8.4.9", probe: probe(), evidence: evidence, tcpProbe: Self.tcpReachedAtTwo)
        #expect(recovered.hops.map(\.ipAddress) == [nil, "8.8.4.9"])
        #expect(recovered.requests.isEmpty)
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
}
