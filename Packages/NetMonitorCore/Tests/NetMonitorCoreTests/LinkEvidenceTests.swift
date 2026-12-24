import Foundation
import Testing
@testable import NetMonitorCore

typealias InterfaceAddress = NetworkUtilities.InterfaceAddress
typealias LinkEvidence = NetworkUtilities.LinkEvidence

/// A device with Wi-Fi, a site VPN and a mesh VPN, for the tests of what is on its links.
enum LinkFixtures {
    static let up: Int32 = 0x1
    static let gateway: Int32 = 0x2
    static let host: Int32 = 0x4

    /// One routing-table message: the header, then the destination, a 16-byte IPv4 gateway
    /// and the netmask.
    static func routeMessage(flags: Int32, destination: String, netmask: [UInt8]?) -> [UInt8] {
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

    static let defaultMessage = routeMessage(flags: up | gateway, destination: "0.0.0.0", netmask: [0, 0, 0, 0])

    /// A gateway route for 192.168.1.128/25 whose gateway field claims 8 of its 16 bytes: read
    /// loosely, the gateway's padding passes for an empty netmask and the route becomes /0.
    static var shortenedGatewayMessage: [UInt8] {
        var message = routeMessage(flags: up | gateway, destination: "192.168.1.128", netmask: [8, 0, 0, 0, 255, 255, 255, 128])
        message[NetworkUtilities.routeMessageHeaderSize + 16] = 8
        return message
    }

    /// A gateway route for 192.168.1.128/25 whose netmask claims 7 of its 8 bytes: both
    /// lengths pad to 8, so the message still adds up, and read loosely the last byte (128)
    /// is taken for padding and the route becomes 192.168.1.0/24.
    static var hiddenNetmaskByteMessage: [UInt8] {
        var message = routeMessage(flags: up | gateway, destination: "192.168.1.128", netmask: [8, 0, 0, 0, 255, 255, 255, 128])
        message[NetworkUtilities.routeMessageHeaderSize + 32] = 7
        return message
    }

    static func address(_ ipv4: String) -> UInt32 {
        NetworkUtilities.ipv4ToUInt32(ipv4) ?? 0
    }

    /// Wi-Fi: 192.168.1.20/24.
    static let wifi = InterfaceAddress(address: address("192.168.1.20"), netmask: 0xFFFF_FF00)
    /// A mesh VPN's tunnel: a /32 whose far end is itself. Peers are reached by routes.
    static let meshTunnel = InterfaceAddress(
        address: address("100.101.1.10"), netmask: .max, peer: address("100.101.1.10"), isPointToPoint: true, isTunnel: true
    )
    /// A site VPN's tunnel: 10.8.0.2/8, far end 10.8.0.1. Most of 10.0.0.0/8 is behind its server.
    static let siteTunnel = InterfaceAddress(
        address: address("10.8.0.2"), netmask: 0xFF00_0000, peer: address("10.8.0.1"), isPointToPoint: true, isTunnel: true
    )
    /// The default route, through the Wi-Fi router.
    static let defaultRoute = NetworkUtilities.GatewayRoute(destination: 0, netmask: 0)

    /// Wi-Fi's own route, as a routing table lists it: 192.168.1.0/24, through no gateway.
    static let wifiRoute = NetworkUtilities.GatewayRoute(destination: address("192.168.1.0"), netmask: 0xFFFF_FF00)

    /// The message of a route through no gateway: its gateway field is the link itself.
    static func connectedMessage(_ destination: String, netmask: [UInt8]) -> [UInt8] {
        var message = routeMessage(flags: up, destination: destination, netmask: netmask)
        let gateway = NetworkUtilities.routeMessageHeaderSize + 16
        message.replaceSubrange(gateway ..< gateway + 16, with: [20, UInt8(AF_LINK), 14, 0, 6] + [UInt8](repeating: 0, count: 15))
        withUnsafeBytes(of: UInt16(message.count)) { message.replaceSubrange(0 ..< 2, with: $0) }
        return message
    }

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

    /// An active gateway route's message.
    private static func route(_ destination: String, netmask: [UInt8]?) -> [UInt8] {
        LinkFixtures.routeMessage(flags: LinkFixtures.up | LinkFixtures.gateway, destination: destination, netmask: netmask)
    }

    @Test("gateway routes are read from a routing-table dump: default, a /24 with a short netmask, and a host route")
    func gatewayRoutesParse() {
        let dump = Self.route("0.0.0.0", netmask: [0, 0, 0, 0])
            + Self.route("10.20.0.0", netmask: [7, 0, 0, 0, 255, 255, 255])
            + LinkFixtures.routeMessage(flags: LinkFixtures.up | LinkFixtures.gateway | LinkFixtures.host, destination: "192.168.1.40", netmask: nil)
            + LinkFixtures.routeMessage(flags: LinkFixtures.up, destination: "192.168.9.0", netmask: [7, 0, 0, 0, 255, 255, 255])

        #expect(NetworkUtilities.parseGatewayRoutes(dump) == [
            LinkFixtures.defaultRoute,
            NetworkUtilities.GatewayRoute(destination: LinkFixtures.address("10.20.0.0"), netmask: 0xFFFF_FF00),
            LinkFixtures.hostRoute("192.168.1.40")
        ])
    }

    /// An unreadable table must not pass for a table with no such route (#747 round 4).
    @Test("a dump that is empty, cut off, or has no active gateway route can't be read")
    func gatewayRoutesOfABadDump() {
        let message = LinkFixtures.defaultMessage

        #expect(NetworkUtilities.parseGatewayRoutes([]) == nil)
        #expect(NetworkUtilities.parseGatewayRoutes(Array(message.dropLast(6))) == nil)
        #expect(NetworkUtilities.parseGatewayRoutes(Array(message.prefix(20))) == nil)
        let down = LinkFixtures.routeMessage(flags: LinkFixtures.gateway, destination: "0.0.0.0", netmask: [0, 0, 0, 0])

        #expect(NetworkUtilities.parseGatewayRoutes(down) == nil)
    }

    /// One entry that can't be read in full spoils the table: the route it held is unknown.
    @Test("a dump with one unreadable gateway entry among good ones can't be read", arguments: [
        "no netmask", "netmask runs past the message", "netmask longer than an address", "netmask with a gap", "destination cut short",
        "gateway cut short", "gateway of an unknown family", "netmask of four bytes",
        "link-layer gateway cut to 8 bytes", "link-layer gateway cut to 12 bytes", "bytes left over",
        "netmask length that hides a set byte"
    ])
    func gatewayRoutesOfAPartlyBadDump(fault: String) {
        var bad: [UInt8]
        switch fault {
        case "no netmask":
            bad = Self.route("10.20.0.0", netmask: nil)
        case "netmask runs past the message":
            bad = Self.route("10.20.0.0", netmask: [12, 0, 0, 0, 255, 255, 255, 0])
        case "netmask longer than an address":
            bad = Self.route("10.20.0.0", netmask: [20] + [UInt8](repeating: 255, count: 19))
        case "netmask with a gap":
            bad = Self.route("10.20.0.0", netmask: [8, 0, 0, 0, 255, 0, 255, 0])
        case "gateway cut short":
            bad = LinkFixtures.shortenedGatewayMessage
        case "link-layer gateway cut to 8 bytes", "link-layer gateway cut to 12 bytes":
            // Legal as a link-layer address, but the rest of the old field is then left unread.
            bad = LinkFixtures.shortenedGatewayMessage
            bad[NetworkUtilities.routeMessageHeaderSize + 16] = fault.hasSuffix("8 bytes") ? 8 : 12
            bad[NetworkUtilities.routeMessageHeaderSize + 17] = UInt8(AF_LINK)
        case "netmask length that hides a set byte":
            bad = LinkFixtures.hiddenNetmaskByteMessage
        case "bytes left over":
            bad = Self.route("10.20.0.0", netmask: [7, 0, 0, 0, 255, 255, 255]) + [0, 0, 0, 0]
            withUnsafeBytes(of: UInt16(bad.count)) { bad.replaceSubrange(0 ..< 2, with: $0) }
        case "gateway of an unknown family":
            bad = Self.route("10.20.0.0", netmask: [7, 0, 0, 0, 255, 255, 255])
            bad[NetworkUtilities.routeMessageHeaderSize + 17] = 99
        case "netmask of four bytes":
            bad = Self.route("10.20.0.0", netmask: [4, 0, 0, 0])
        default:
            bad = Self.route("10.20.0.0", netmask: [7, 0, 0, 0, 255, 255, 255])
            bad[NetworkUtilities.routeMessageHeaderSize] = 6
        }

        #expect(NetworkUtilities.parseGatewayRoutes(LinkFixtures.defaultMessage) == [LinkFixtures.defaultRoute])
        #expect(NetworkUtilities.parseGatewayRoutes(LinkFixtures.defaultMessage + bad) == nil)
        #expect(NetworkUtilities.parseGatewayRoutes(bad + LinkFixtures.defaultMessage) == nil)
    }

    /// Addresses the header lists after the netmask (here an interface name and address) are
    /// stepped over; one it lists that isn't there spoils the entry.
    @Test("a route message with interface addresses after its netmask is read; one it lists but lacks is not")
    func laterAddressesAreWalked() {
        var message = Self.route("10.20.0.0", netmask: [7, 0, 0, 0, 255, 255, 255])
        message += [20, UInt8(AF_LINK), 4, 0, 6, 3, 6, 0] + Array("en0".utf8) + [UInt8](repeating: 0, count: 9)
        message += [16, UInt8(AF_INET), 0, 0, 192, 168, 1, 20] + [UInt8](repeating: 0, count: 8)
        withUnsafeBytes(of: UInt16(message.count)) { message.replaceSubrange(0 ..< 2, with: $0) }
        var missing = message
        withUnsafeBytes(of: Int32(0x1 | 0x2 | 0x4 | 0x10 | 0x20)) { message.replaceSubrange(12 ..< 16, with: $0) }
        withUnsafeBytes(of: Int32(0x1 | 0x2 | 0x4 | 0x10 | 0x20 | 0x80)) { missing.replaceSubrange(12 ..< 16, with: $0) }

        #expect(NetworkUtilities.parseGatewayRoutes(message) == [
            NetworkUtilities.GatewayRoute(destination: LinkFixtures.address("10.20.0.0"), netmask: 0xFFFF_FF00)
        ])
        #expect(NetworkUtilities.parseGatewayRoutes(missing) == nil)
    }

    /// A link-layer address must hold the name, address and selector it says it has.
    @Test("a link-layer gateway shorter than its own parts spoils the entry")
    func linkLayerGatewayMustHoldItsParts() {
        let header = NetworkUtilities.routeMessageHeaderSize
        var message = Self.route("10.20.0.0", netmask: nil)
        // 12 bytes, but a 3-byte name and a 6-byte address need 17.
        message.replaceSubrange((header + 16)..., with: [12, UInt8(AF_LINK), 4, 0, 6, 3, 6, 0, 0, 0, 0, 0] + [7, 0, 0, 0, 255, 255, 255, 0])
        withUnsafeBytes(of: UInt16(message.count)) { message.replaceSubrange(0 ..< 2, with: $0) }
        withUnsafeBytes(of: Int32(0x1 | 0x2 | 0x4)) { message.replaceSubrange(12 ..< 16, with: $0) }

        #expect(NetworkUtilities.parseGatewayRoutes(message) == nil)
    }

    /// A gateway may be a link-layer or an IPv6 address; neither spoils the table.
    @Test("a gateway route whose gateway is a link-layer or IPv6 address is read", arguments: [20, 28], [AF_LINK, AF_INET6])
    func otherGatewayFamiliesAreRead(length: Int, family: Int32) {
        // A link-layer address may be either length; an IPv6 router is always 28 bytes.
        guard family == AF_LINK || length == 28 else { return }
        let header = NetworkUtilities.routeMessageHeaderSize
        var message = Self.route("10.20.0.0", netmask: nil)
        let gateway = [UInt8(length), UInt8(family)] + [UInt8](repeating: 0, count: length - 2)
        message.replaceSubrange((header + 16)..., with: gateway + [7, 0, 0, 0, 255, 255, 255, 0])
        withUnsafeBytes(of: UInt16(message.count)) { message.replaceSubrange(0 ..< 2, with: $0) }
        withUnsafeBytes(of: Int32(0x1 | 0x2 | 0x4)) { message.replaceSubrange(12 ..< 16, with: $0) }

        #expect(NetworkUtilities.parseGatewayRoutes(message) == [
            NetworkUtilities.GatewayRoute(destination: LinkFixtures.address("10.20.0.0"), netmask: 0xFFFF_FF00)
        ])
    }

    /// Proof of one hop and permission to ask a remote node are separate questions: a target
    /// inside one of this device's networks may be local even when nothing proves it one hop away.
    @Test("a target's standing: proven on-link, possibly local, or elsewhere", arguments: [
        ("192.168.1.40", "wifi", "onLink"), ("192.168.1.40", "site", "possiblyLocal"), ("192.168.1.40", "none", "possiblyLocal"),
        ("10.8.0.1", "site", "onLink"), ("10.8.0.77", "site", "possiblyLocal"), ("10.8.0.1", "wifi", "possiblyLocal"),
        ("127.0.0.1", "none", "onLink"), ("8.8.4.9", "wifi", "elsewhere"),
        ("8.8.4.9", "site", "possiblyLocal"), ("8.8.4.9", "mesh", "possiblyLocal"), ("8.8.4.9", "none", "possiblyLocal"),
        ("100.102.2.70", "mesh", "possiblyLocal"), ("not an address", "wifi", "possiblyLocal")
    ])
    func standing(address: String, sentFrom: String, expected: String) {
        let sources = ["wifi": LinkFixtures.wifi, "site": LinkFixtures.siteTunnel, "mesh": LinkFixtures.meshTunnel]
        let standings: [String: NetworkUtilities.LinkStanding] = ["onLink": .onLink, "possiblyLocal": .possiblyLocal, "elsewhere": .elsewhere]

        #expect(LinkFixtures.evidence(from: sources[sentFrom]).standing(of: address) == standings[expected])
    }

    /// Disclosed cost: an interface that claims every address leaves nothing provably elsewhere.
    @Test("an interface whose netmask covers everything makes every target possibly local")
    func catchAllInterfaceMayHoldAnything() {
        let catchAll = InterfaceAddress(address: LinkFixtures.address("10.9.0.2"), netmask: 0)
        let evidence = LinkEvidence(interfaces: [catchAll], source: catchAll.address, gatewayRoutes: [LinkFixtures.defaultRoute])

        #expect(evidence.standing(of: "8.8.4.9") == .possiblyLocal)
    }

    @Test("with no interface listed, every target may be local")
    func unknownInterfacesMayBeLocal() {
        let nothing = LinkEvidence(interfaces: [], source: nil, gatewayRoutes: nil)

        #expect(nothing.standing(of: "8.8.4.9") == .possiblyLocal)
        #expect(nothing.standing(of: "127.0.0.1") == .onLink)
    }

    @Test("with no gateway route known, a subnet address is not on-link")
    func emptyTableIsUnknown() {
        #expect(!LinkFixtures.evidence(from: LinkFixtures.wifi, gatewayRoutes: []).isOnLink("192.168.1.40"))
    }

    // MARK: - A network with no router

    /// The table lists the link's own route and no gateway route, so it was read, and there is
    /// no router. Any other list (nothing, or another network's route) may be a table this
    /// app isn't shown.
    @Test("with no gateway route, a subnet address is on-link only when the table lists the link's own route", arguments: [
        ("own route", true), ("nothing", false), ("another network", false), ("a wider route", false)
    ])
    func routerlessNetwork(listed: String, expected: Bool) {
        let routes: [NetworkUtilities.GatewayRoute] = switch listed {
        case "own route": [LinkFixtures.wifiRoute]
        case "another network": [NetworkUtilities.GatewayRoute(destination: 0x7F00_0000, netmask: 0xFF00_0000)]
        case "a wider route": [NetworkUtilities.GatewayRoute(destination: LinkFixtures.address("192.168.0.0"), netmask: 0xFFFF_0000)]
        default: []
        }
        var evidence = LinkFixtures.evidence(from: LinkFixtures.wifi, gatewayRoutes: [])
        evidence.connectedRoutes = routes

        #expect(evidence.isOnLink("192.168.1.40") == expected)
        #expect(!evidence.isOnLink("192.168.2.40"))
        // Without the gateway routes being known, the link's own route proves nothing.
        evidence.gatewayRoutes = nil
        #expect(!evidence.isOnLink("192.168.1.40"))
    }

    @Test("connected routes are read from a dump with no gateway route in it")
    func connectedRoutesParse() {
        let wifi = LinkFixtures.connectedMessage("192.168.1.0", netmask: [7, 0, 0, 0, 255, 255, 255])
        let down = LinkFixtures.routeMessage(flags: 0, destination: "10.1.0.0", netmask: [6, 0, 0, 0, 255, 255])

        #expect(NetworkUtilities.parseConnectedRoutes(wifi + down) == [LinkFixtures.wifiRoute])
        // A gateway route in the dump: the list of gateway routes that came back without it was wrong.
        #expect(NetworkUtilities.parseConnectedRoutes(wifi + LinkFixtures.defaultMessage) == nil)
        #expect(NetworkUtilities.parseConnectedRoutes([]) == nil)
        #expect(NetworkUtilities.parseConnectedRoutes(Array(wifi.dropLast(6))) == nil)
    }

    // MARK: - Tunnels are told by name

    @Test("a tunnel's interface is told by its name", arguments: [
        ("utun3", true), ("ipsec0", true), ("ppp0", true), ("en0", false), ("pdp_ip0", false), ("bridge100", false), ("awdl0", false)
    ])
    func tunnelNames(name: String, expected: Bool) {
        #expect(NetworkUtilities.isTunnel(interface: name) == expected)
    }

    /// The real lookups on this host, which has a default route: the routing table is readable,
    /// and the kernel sends to an outside address from one of this host's interfaces.
    @Test("this host's routing table and selected source are readable", .enabled(if: LiveTestGate.isEnabled))
    func liveEvidenceIsReadable() throws {
        let routes = try #require(NetworkUtilities.gatewayRoutes())
        let source = try #require(NetworkUtilities.selectedSource(for: "192.0.2.1"))

        #expect(routes.contains { $0.netmask == 0 })
        #expect(NetworkUtilities.LocalNetworks.current().ipv4.contains { $0.address == source })
        #expect(LinkEvidence.standing(of: "192.0.2.1") != .onLink)
        // This host's own router is on its link.
        if let router = NetworkUtilities.detectRoutedGateway() {
            #expect(LinkEvidence.standing(of: router) == .onLink)
        }
    }
}
