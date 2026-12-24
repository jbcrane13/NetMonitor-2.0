import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore

// MARK: - The route this device would use (#747): no router on the network, a tunnel,
// a target that answers only on a retry, and a remote route longer than the limit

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

    /// A split-tunnel VPN sends a publicly numbered address (an internal host, say) into its
    /// tunnel, though no interface's own network holds it. The address is not named to anyone.
    @Test("a public target sent into a tunnel is not sent to check-host.net", arguments: [true, false])
    func tunnelledPublicTargetStaysHere(hasICMPSocket: Bool) async {
        for tunnel in [Link.siteTunnel, Link.meshTunnel] {
            await Self.expectNoRoute(Self.trace(
                "8.8.4.9", probe: hasICMPSocket ? Self.echo : Self.noSocket, evidence: Link.evidence(from: tunnel), tcpProbe: Self.tcpReached
            ))
        }
    }

    /// The kernel's choice couldn't be read, and there is a tunnel it could have chosen.
    @Test("with a tunnel up and no known source, a public target is not sent to check-host.net")
    func unknownSourceBesideATunnelStaysHere() async {
        await Self.expectNoRoute(Self.trace("8.8.4.9", probe: Self.echo, evidence: Link.evidence(from: nil), tcpProbe: Self.tcpReached))
    }

    /// With no ICMP socket, the TCP trace still shows a tunnelled target it reaches further on.
    @Test("with no ICMP socket, a public target behind a tunnel is traced over TCP")
    func tunnelledPublicTargetIsTracedOverTCP() async {
        let trace = await Self.trace("8.8.4.9", probe: Self.noSocket, evidence: Link.evidence(from: Link.siteTunnel)) { _, ttl in
            ttl < 3 ? .timeout : .connected(9)
        }

        #expect(trace.hops.map(\.ipAddress) == [nil, nil, "8.8.4.9"])
        #expect(trace.requests.isEmpty)
    }

    /// An iPhone's cellular interface is point-to-point like a tunnel, and is not one.
    @Test("a public target sent over a point-to-point interface that is no tunnel still goes to check-host.net")
    func cellularTargetStillGoesRemote() async {
        let cellular = InterfaceAddress(address: Link.address("10.33.7.4"), netmask: .max, peer: Link.address("10.33.7.4"), isPointToPoint: true)
        let evidence = LinkEvidence(interfaces: [cellular, Link.siteTunnel], source: cellular.address, gatewayRoutes: [Link.defaultRoute])

        let trace = await Self.trace("8.8.4.9", probe: Self.echo, evidence: evidence)

        #expect(trace.hops.map(\.ipAddress) == ["8.8.4.1"])
        #expect(!trace.requests.isEmpty)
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
        await Self.expectNoRoute(Self.trace("8.8.4.9", probe: probe, evidence: evidence, tcpProbe: Self.tcpReached))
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
