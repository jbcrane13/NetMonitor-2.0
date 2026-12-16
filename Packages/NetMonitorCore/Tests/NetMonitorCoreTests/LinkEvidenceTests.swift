import Foundation
import Testing
@testable import NetMonitorCore

/// A device with Wi-Fi, a site VPN and a mesh VPN, for the tests of what is on its links.
enum LinkFixtures {
    static func address(_ ipv4: String) -> UInt32 {
        NetworkUtilities.ipv4ToUInt32(ipv4) ?? 0
    }

    /// Wi-Fi: 192.168.1.20/24.
    static let wifi = InterfaceAddress(address: address("192.168.1.20"), netmask: 0xFFFF_FF00)
    /// A mesh VPN's tunnel: a /32 whose far end is itself. Peers are reached by routes.
    static let meshTunnel = InterfaceAddress(
        address: address("100.101.1.10"), netmask: .max, peer: address("100.101.1.10"), isPointToPoint: true
    )
    /// A site VPN's tunnel: 10.8.0.2/8, far end 10.8.0.1. Most of 10.0.0.0/8 is behind its server.
    static let siteTunnel = InterfaceAddress(
        address: address("10.8.0.2"), netmask: 0xFF00_0000, peer: address("10.8.0.1"), isPointToPoint: true
    )
    /// The default route, through the Wi-Fi router.
    static let defaultRoute = NetworkUtilities.GatewayRoute(destination: 0, netmask: 0)

    static func hostRoute(_ ipv4: String) -> NetworkUtilities.GatewayRoute {
        NetworkUtilities.GatewayRoute(destination: address(ipv4), netmask: .max)
    }

    /// What the device knows about reaching a target: the interface the kernel sends from
    /// and the routes through a gateway.
    static func evidence(
        from source: InterfaceAddress?, gatewayRoutes: [NetworkUtilities.GatewayRoute]? = [defaultRoute]
    ) -> LinkEvidence {
        LinkEvidence(interfaces: [wifi, siteTunnel, meshTunnel], source: source?.address, gatewayRoutes: gatewayRoutes)
    }
}

/// What proves a target is on a link this device is on (#747).
@Suite("link evidence (#747)")
struct LinkEvidenceTests {

    /// A target reached through a tunnel is on its link only when it is one of the tunnel's two
    /// ends: the tunnel's netmask and routes say what is sent into it, not what is at its far
    /// end. A mesh VPN peer (100.102.2.70) is on no link this device can see, so it is unknown,
    /// whatever its reply looked like (#747 round 3).
    @Test("through a tunnel, only its far end is on-link", arguments: [
        ("10.8.0.1", true), ("10.8.0.77", false), ("10.20.0.10", false)
    ])
    func onLinkThroughASiteTunnel(address: String, expected: Bool) {
        #expect(LinkFixtures.evidence(from: LinkFixtures.siteTunnel).isOnLink(address) == expected)
    }

    /// A gateway route wins over the link's own route when it is at least as specific; a wider
    /// one (the default route, a /16) loses to the link's /24.
    @Test("only a gateway route at least as specific as the link's covers a subnet address", arguments: [
        (UInt32(0xFFFF_FFFF), false), (0xFFFF_FF80, false), (0xFFFF_FF00, false), (0xFFFF_0000, true), (0, true)
    ])
    func gatewayRouteSpecificity(netmask: UInt32, expected: Bool) {
        let route = NetworkUtilities.GatewayRoute(destination: LinkFixtures.address("192.168.1.40") & netmask, netmask: netmask)

        #expect(LinkFixtures.evidence(from: LinkFixtures.wifi, gatewayRoutes: [route]).isOnLink("192.168.1.40") == expected)
    }

    @Test("a gateway host route to a tunnel's far end means the far end is not on-link")
    func gatewayRouteToTheTunnelFarEnd() {
        #expect(!LinkFixtures.evidence(from: LinkFixtures.siteTunnel, gatewayRoutes: [LinkFixtures.hostRoute("10.8.0.1")]).isOnLink("10.8.0.1"))
    }

    // MARK: - Reading the routing table (#747 round 3)

    /// One routing-table message: the header, then the destination, gateway and netmask.
    private static func routeMessage(flags: Int32, destination: String, netmask: [UInt8]?) -> [UInt8] {
        func socketAddress(_ ipv4: String) -> [UInt8] {
            [16, UInt8(AF_INET), 0, 0] + ipv4.split(separator: ".").map { UInt8($0) ?? 0 } + [UInt8](repeating: 0, count: 8)
        }
        var addresses = socketAddress(destination) + socketAddress("192.168.1.1")
        var present: Int32 = 0x1 | 0x2
        if let netmask {
            addresses += netmask + [UInt8](repeating: 0, count: (4 - netmask.count % 4) % 4)
            present |= 0x4
        }
        var message = [UInt8](repeating: 0, count: NetworkUtilities.routeMessageHeaderSize) + addresses
        withUnsafeBytes(of: UInt16(message.count)) { message.replaceSubrange(0 ..< 2, with: $0) }
        withUnsafeBytes(of: flags) { message.replaceSubrange(8 ..< 12, with: $0) }
        withUnsafeBytes(of: present) { message.replaceSubrange(12 ..< 16, with: $0) }
        return message
    }

    private static let up: Int32 = 0x1
    private static let gateway: Int32 = 0x2
    private static let host: Int32 = 0x4

    @Test("gateway routes are read from a routing-table dump: default, a /24 with a short netmask, and a host route")
    func gatewayRoutesParse() {
        let dump = Self.routeMessage(flags: Self.up | Self.gateway, destination: "0.0.0.0", netmask: [0, 0, 0, 0])
            + Self.routeMessage(flags: Self.up | Self.gateway, destination: "10.20.0.0", netmask: [7, 0, 0, 0, 255, 255, 255])
            + Self.routeMessage(flags: Self.up | Self.gateway | Self.host, destination: "192.168.1.40", netmask: nil)
            + Self.routeMessage(flags: Self.up, destination: "192.168.9.0", netmask: [7, 0, 0, 0, 255, 255, 255])

        #expect(NetworkUtilities.parseGatewayRoutes(dump) == [
            LinkFixtures.defaultRoute,
            NetworkUtilities.GatewayRoute(destination: LinkFixtures.address("10.20.0.0"), netmask: 0xFFFF_FF00),
            LinkFixtures.hostRoute("192.168.1.40")
        ])
    }

    private static let defaultMessage = routeMessage(flags: up | gateway, destination: "0.0.0.0", netmask: [0, 0, 0, 0])

    /// An unreadable table must not pass for a table with no such route (#747 round 4).
    @Test("a dump that is empty, cut off, or has no active gateway route can't be read")
    func gatewayRoutesOfABadDump() {
        let message = Self.defaultMessage

        #expect(NetworkUtilities.parseGatewayRoutes([]) == nil)
        #expect(NetworkUtilities.parseGatewayRoutes(Array(message.dropLast(6))) == nil)
        #expect(NetworkUtilities.parseGatewayRoutes(Array(message.prefix(20))) == nil)
        #expect(NetworkUtilities.parseGatewayRoutes(Self.routeMessage(flags: Self.gateway, destination: "0.0.0.0", netmask: [0, 0, 0, 0])) == nil)
    }

    /// One entry that can't be read in full spoils the table: the route it held is unknown.
    @Test("a dump with one unreadable gateway entry among good ones can't be read", arguments: [
        "no netmask", "netmask runs past the message", "netmask longer than an address", "netmask with a gap", "destination cut short"
    ])
    func gatewayRoutesOfAPartlyBadDump(fault: String) {
        var bad: [UInt8]
        switch fault {
        case "no netmask":
            bad = Self.routeMessage(flags: Self.up | Self.gateway, destination: "10.20.0.0", netmask: nil)
        case "netmask runs past the message":
            bad = Self.routeMessage(flags: Self.up | Self.gateway, destination: "10.20.0.0", netmask: [12, 0, 0, 0, 255, 255, 255, 0])
        case "netmask longer than an address":
            bad = Self.routeMessage(flags: Self.up | Self.gateway, destination: "10.20.0.0", netmask: [20] + [UInt8](repeating: 255, count: 19))
        case "netmask with a gap":
            bad = Self.routeMessage(flags: Self.up | Self.gateway, destination: "10.20.0.0", netmask: [8, 0, 0, 0, 255, 0, 255, 0])
        default:
            bad = Self.routeMessage(flags: Self.up | Self.gateway, destination: "10.20.0.0", netmask: [7, 0, 0, 0, 255, 255, 255])
            bad[NetworkUtilities.routeMessageHeaderSize] = 6
        }

        #expect(NetworkUtilities.parseGatewayRoutes(Self.defaultMessage) == [LinkFixtures.defaultRoute])
        #expect(NetworkUtilities.parseGatewayRoutes(Self.defaultMessage + bad) == nil)
        #expect(NetworkUtilities.parseGatewayRoutes(bad + Self.defaultMessage) == nil)
    }

    @Test("with no gateway route known, a subnet address is not on-link")
    func emptyTableIsUnknown() {
        #expect(!LinkFixtures.evidence(from: LinkFixtures.wifi, gatewayRoutes: []).isOnLink("192.168.1.40"))
    }

    /// The real lookups on this host, which has a default route: the routing table is readable,
    /// and the kernel sends to an outside address from one of this host's interfaces.
    @Test("this host's routing table and selected source are readable", .enabled(if: LiveTestGate.isEnabled))
    func liveEvidenceIsReadable() throws {
        let routes = try #require(NetworkUtilities.gatewayRoutes())
        let source = try #require(LinkEvidence.selectedSource(for: "192.0.2.1"))

        #expect(routes.contains { $0.netmask == 0 })
        #expect(LinkEvidence.currentInterfaces().contains { $0.address == source })
        #expect(!LinkEvidence.isOnLink("192.0.2.1"))
        // This host's own router is on its link.
        if let router = NetworkUtilities.detectRoutedGateway() {
            #expect(LinkEvidence.isOnLink(router))
        }
    }
}
