import Darwin
import Testing
@testable import NetMonitorCore

struct NetworkUtilitiesTests {

    // MARK: - ipv4ToUInt32

    @Test("ipv4ToUInt32 converts valid addresses correctly")
    func ipv4ToUInt32ValidAddresses() {
        #expect(NetworkUtilities.ipv4ToUInt32("192.168.1.1") == 0xC0A80101)
        #expect(NetworkUtilities.ipv4ToUInt32("0.0.0.0") == 0)
        #expect(NetworkUtilities.ipv4ToUInt32("255.255.255.255") == 0xFFFFFFFF)
        #expect(NetworkUtilities.ipv4ToUInt32("10.0.0.1") == 0x0A000001)
        #expect(NetworkUtilities.ipv4ToUInt32("172.16.254.1") == 0xAC10FE01)
    }

    @Test("ipv4ToUInt32 returns nil for invalid inputs")
    func ipv4ToUInt32InvalidInputs() {
        #expect(NetworkUtilities.ipv4ToUInt32("") == nil)
        #expect(NetworkUtilities.ipv4ToUInt32("192.168.1") == nil)          // too few octets
        #expect(NetworkUtilities.ipv4ToUInt32("192.168.1.1.1") == nil)      // too many octets
        #expect(NetworkUtilities.ipv4ToUInt32("abc.def.ghi.jkl") == nil)    // non-numeric
        #expect(NetworkUtilities.ipv4ToUInt32("256.0.0.1") == nil)          // octet overflow (>255)
        #expect(NetworkUtilities.ipv4ToUInt32("192.168.1.-1") == nil)       // negative octet
        #expect(NetworkUtilities.ipv4ToUInt32(".192.168.1.1") == nil)       // leading dot
        #expect(NetworkUtilities.ipv4ToUInt32("192.168.1.") == nil)         // trailing dot
        #expect(NetworkUtilities.ipv4ToUInt32("192..168.1") == nil)         // adjacent dots
        #expect(NetworkUtilities.ipv4ToUInt32(" 192.168.1.1") == nil)       // leading whitespace
        #expect(NetworkUtilities.ipv4ToUInt32("192.168.1.1 ") == nil)       // trailing whitespace
        #expect(NetworkUtilities.ipv4ToUInt32("192.168.1.1\n") == nil)      // trailing newline
        #expect(NetworkUtilities.ipv4ToUInt32("...") == nil)                // dots only
    }

    // MARK: - uint32ToIPv4

    @Test("uint32ToIPv4 converts correctly")
    func uint32ToIPv4() {
        #expect(NetworkUtilities.uint32ToIPv4(0xC0A80101) == "192.168.1.1")
        #expect(NetworkUtilities.uint32ToIPv4(0) == "0.0.0.0")
        #expect(NetworkUtilities.uint32ToIPv4(0xFFFFFFFF) == "255.255.255.255")
        #expect(NetworkUtilities.uint32ToIPv4(0x0A000001) == "10.0.0.1")
    }

    @Test("ipv4ToUInt32 and uint32ToIPv4 round-trip")
    func roundTrip() {
        let addresses = ["192.168.1.1", "10.0.0.254", "172.16.0.1", "1.1.1.1", "8.8.8.8"]
        for addr in addresses {
            guard let value = NetworkUtilities.ipv4ToUInt32(addr) else {
                Issue.record("Expected valid IP: \(addr)")
                continue
            }
            #expect(NetworkUtilities.uint32ToIPv4(value) == addr)
        }
        // Boundary values
        #expect(NetworkUtilities.uint32ToIPv4(0) == "0.0.0.0")
        #expect(NetworkUtilities.uint32ToIPv4(UInt32.max) == "255.255.255.255")
    }

    // MARK: - IPv4Network.contains

    @Test("IPv4Network contains IP inside /24 network")
    func networkContainsIPInside() {
        // 192.168.1.0/24
        let netmask: UInt32 = 0xFFFFFF00
        let interfaceAddr: UInt32 = 0xC0A80164  // 192.168.1.100
        let networkAddr = interfaceAddr & netmask
        let broadcastAddr = networkAddr | ~netmask

        let network = NetworkUtilities.IPv4Network(
            networkAddress: networkAddr,
            broadcastAddress: broadcastAddr,
            interfaceAddress: interfaceAddr,
            netmask: netmask
        )

        #expect(network.contains(ipAddress: "192.168.1.1") == true)
        #expect(network.contains(ipAddress: "192.168.1.100") == true)
        #expect(network.contains(ipAddress: "192.168.1.254") == true)
        #expect(network.contains(ipAddress: "192.168.1.0") == true)   // network address
    }

    @Test("IPv4Network does not contain IP outside network")
    func networkContainsIPOutside() {
        let netmask: UInt32 = 0xFFFFFF00
        let interfaceAddr: UInt32 = 0xC0A80164  // 192.168.1.100
        let networkAddr = interfaceAddr & netmask
        let broadcastAddr = networkAddr | ~netmask

        let network = NetworkUtilities.IPv4Network(
            networkAddress: networkAddr,
            broadcastAddress: broadcastAddr,
            interfaceAddress: interfaceAddr,
            netmask: netmask
        )

        #expect(network.contains(ipAddress: "192.168.2.1") == false)
        #expect(network.contains(ipAddress: "10.0.0.1") == false)
        #expect(network.contains(ipAddress: "") == false)
        #expect(network.contains(ipAddress: "invalid") == false)
    }

    // MARK: - IPv4Network.prefixLength

    @Test("IPv4Network prefixLength matches netmask bit count")
    func networkPrefixLength() {
        // /24 — 24 bits set
        let net24 = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80101,
            netmask: 0xFFFFFF00
        )
        #expect(net24.prefixLength == 24)

        // /16 — 16 bits set
        let net16 = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80000,
            broadcastAddress: 0xC0A8FFFF,
            interfaceAddress: 0xC0A80101,
            netmask: 0xFFFF0000
        )
        #expect(net16.prefixLength == 16)

        // /8 — 8 bits set
        let net8 = NetworkUtilities.IPv4Network(
            networkAddress: 0x0A000000,
            broadcastAddress: 0x0AFFFFFF,
            interfaceAddress: 0x0A000001,
            netmask: 0xFF000000
        )
        #expect(net8.prefixLength == 8)
    }

    // MARK: - IPv4Network.hostAddresses

    @Test("hostAddresses returns requested count within /24")
    func hostAddressesCount() {
        // 192.168.1.0/24 — 254 hosts
        let network = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80164,  // 192.168.1.100
            netmask: 0xFFFFFF00
        )

        let addresses = network.hostAddresses(limit: 10)
        #expect(addresses.count == 10)
    }

    @Test("hostAddresses excludes interface address by default")
    func hostAddressesExcludesInterface() {
        let network = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80164,  // 192.168.1.100
            netmask: 0xFFFFFF00
        )

        let addresses = network.hostAddresses(limit: 254)
        #expect(!addresses.contains("192.168.1.100"))
        #expect(addresses.count == 253)  // 254 hosts - 1 interface address
    }

    @Test("hostAddresses includes interface when excludingInterface is false")
    func hostAddressesIncludesInterface() {
        let network = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80164,  // 192.168.1.100
            netmask: 0xFFFFFF00
        )

        let addresses = network.hostAddresses(limit: 254, excludingInterface: false)
        #expect(addresses.contains("192.168.1.100"))
        #expect(addresses.count == 254)
    }

    @Test("hostAddresses returns empty for zero limit")
    func hostAddressesZeroLimit() {
        let network = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80164,
            netmask: 0xFFFFFF00
        )
        #expect(network.hostAddresses(limit: 0).isEmpty)
    }

    @Test("hostAddresses returns empty for point-to-point /31 equivalent")
    func hostAddressesPointToPoint() {
        // broadcastAddress - networkAddress == 1 means only 2 addresses, no valid host range
        let network = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A80101,
            interfaceAddress: 0xC0A80100,
            netmask: 0xFFFFFFFE
        )
        #expect(network.hostAddresses(limit: 10).isEmpty)
    }

    @Test("hostAddresses all returned addresses are valid IPv4 strings")
    func hostAddressesAreValidIPs() {
        let network = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80101,
            netmask: 0xFFFFFF00
        )
        let addresses = network.hostAddresses(limit: 20, excludingInterface: false)
        for addr in addresses {
            let parts = addr.split(separator: ".")
            #expect(parts.count == 4)
        }
    }

    // MARK: - detectSubnet (system-dependent)

    @Test("detectSubnet returns three-octet prefix or nil")
    func detectSubnetFormat() {
        let result = NetworkUtilities.detectSubnet()
        if let subnet = result {
            let parts = subnet.split(separator: ".")
            #expect(parts.count == 3)
        }
        // nil is valid when no network interface is available in test environment
    }

    // MARK: - detectDefaultGateway (system-dependent)

    @Test("detectDefaultGateway returns valid IPv4 or nil")
    func detectDefaultGatewayFormat() {
        let result = NetworkUtilities.detectDefaultGateway()
        if let gateway = result {
            let parts = gateway.split(separator: ".")
            #expect(parts.count == 4)
        }
        // nil is valid when no network interface is available in test environment
    }
}

// MARK: - IPv4Network Extended Tests

struct IPv4NetworkExtendedTests {

    // MARK: - CIDR Parsing via prefixLength

    @Test func prefixLength8ForClassANetmask() {
        // 10.0.0.0/8
        let net = NetworkUtilities.IPv4Network(
            networkAddress: 0x0A000000,
            broadcastAddress: 0x0AFFFFFF,
            interfaceAddress: 0x0A000001,
            netmask: 0xFF000000
        )
        #expect(net.prefixLength == 8)
    }

    @Test func prefixLength16ForClassBNetmask() {
        // 172.16.0.0/16
        let net = NetworkUtilities.IPv4Network(
            networkAddress: 0xAC100000,
            broadcastAddress: 0xAC10FFFF,
            interfaceAddress: 0xAC100001,
            netmask: 0xFFFF0000
        )
        #expect(net.prefixLength == 16)
    }

    @Test func prefixLength24ForClassCNetmask() {
        // 192.168.1.0/24
        let net = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80164,
            netmask: 0xFFFFFF00
        )
        #expect(net.prefixLength == 24)
    }

    @Test func prefixLength32ForHostRoute() {
        // 192.168.1.1/32 — single host
        let addr: UInt32 = 0xC0A80101
        let net = NetworkUtilities.IPv4Network(
            networkAddress: addr,
            broadcastAddress: addr,
            interfaceAddress: addr,
            netmask: 0xFFFFFFFF
        )
        #expect(net.prefixLength == 32)
    }

    // MARK: - Equatable

    @Test func equalNetworksAreEqual() {
        let net1 = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80101,
            netmask: 0xFFFFFF00
        )
        let net2 = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80101,
            netmask: 0xFFFFFF00
        )
        #expect(net1 == net2)
    }

    @Test func networksWithDifferentInterfaceAddressAreNotEqual() {
        let net1 = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80101,
            netmask: 0xFFFFFF00
        )
        let net2 = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80164,
            netmask: 0xFFFFFF00
        )
        #expect(net1 != net2)
    }

    // MARK: - Hashable (Set deduplication)

    @Test func hashableSetDeduplicatesIdenticalNetworks() {
        let net1 = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80101,
            netmask: 0xFFFFFF00
        )
        let net2 = NetworkUtilities.IPv4Network(
            networkAddress: 0xC0A80100,
            broadcastAddress: 0xC0A801FF,
            interfaceAddress: 0xC0A80101,
            netmask: 0xFFFFFF00
        )
        let net3 = NetworkUtilities.IPv4Network(
            networkAddress: 0x0A000000,
            broadcastAddress: 0x0AFFFFFF,
            interfaceAddress: 0x0A000001,
            netmask: 0xFF000000
        )
        let set: Set<NetworkUtilities.IPv4Network> = [net1, net2, net3]
        #expect(set.count == 2)
    }

    // MARK: - Invalid CIDR (via prefixLength boundary)

    @Test func zeroNetmaskGivesPrefixLengthZero() {
        // A netmask of 0 (prefix /0) is technically valid but unusual
        let net = NetworkUtilities.IPv4Network(
            networkAddress: 0x00000000,
            broadcastAddress: 0xFFFFFFFF,
            interfaceAddress: 0xC0A80101,
            netmask: 0x00000000
        )
        #expect(net.prefixLength == 0)
    }

    @Test func hostAddressesEmptyForNetworkWithNoRoom() {
        // broadcastAddress == networkAddress: no hosts
        let addr: UInt32 = 0xC0A80101
        let net = NetworkUtilities.IPv4Network(
            networkAddress: addr,
            broadcastAddress: addr,
            interfaceAddress: addr,
            netmask: 0xFFFFFFFF
        )
        #expect(net.hostAddresses(limit: 10).isEmpty)
    }

    // MARK: - Routed gateway (#722)

    // Flags and layout as this Mac's own table gives them: a default route's record is the
    // header, a 16-byte destination, a 16-byte gateway whose padding carries the interface
    // index, a zero-length netmask (4 bytes) and the interface's address.
    private static let up: Int32 = RTF_UP | RTF_GATEWAY | RTF_STATIC
    private static let scoped: Int32 = 0x1000000

    private static func address(_ first: UInt8, _ second: UInt8, _ third: UInt8, _ fourth: UInt8, family: UInt8 = UInt8(AF_INET)) -> [UInt8] {
        [16, family, 0, 0, first, second, third, fourth, 0, 0, 0, 0, 0, 0, 0, 0]
    }

    /// One routing message. `netmask` is the mask's sockaddr as the system writes it; nil leaves
    /// the mask out of the message altogether.
    private static func route(
        flags: Int32 = up,
        destination: [UInt8] = address(0, 0, 0, 0),
        gateway: [UInt8] = address(192, 168, 2, 1),
        netmask: [UInt8]? = [0, 0, 0, 0]
    ) -> [UInt8] {
        let body = destination + gateway + (netmask ?? []) + address(192, 168, 2, 16)
        var header = rt_msghdr()
        header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + body.count)
        header.rtm_version = UInt8(RTM_VERSION)
        header.rtm_type = UInt8(RTM_GET)
        header.rtm_flags = flags
        header.rtm_addrs = RTA_DST | RTA_GATEWAY | RTA_IFA | (netmask == nil ? 0 : RTA_NETMASK)
        return withUnsafeBytes(of: header) { Array($0) } + body
    }

    @Test("The default route's gateway is found")
    func defaultRouteGateway() {
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: Self.route()) == "192.168.2.1")
    }

    @Test("A default route with a full-length zero netmask is still the default route")
    func defaultRouteWithAFullZeroNetmask() {
        let routes = Self.route(netmask: Self.address(0, 0, 0, 0))
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: routes) == "192.168.2.1")
    }

    @Test("A 0.0.0.0/1 route, as a VPN adds, is not the default route")
    func splitPrefixRouteIsNotTheDefaultRoute() {
        let half = Self.route(gateway: Self.address(10, 8, 0, 1), netmask: [5, 0, 0, 0, 128, 0, 0, 0])
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: half) == nil)
        // Beside the real default route, it is passed over.
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: half + Self.route()) == "192.168.2.1")
    }

    @Test("A host route to 0.0.0.0 is not the default route")
    func hostRouteIsNotTheDefaultRoute() {
        let host = Self.route(flags: Self.up | RTF_HOST, gateway: Self.address(10, 8, 0, 1), netmask: nil)
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: host) == nil)
    }

    @Test("A default route scoped to another interface is passed over")
    func scopedDefaultRouteIsPassedOver() {
        let other = Self.route(flags: Self.up | Self.scoped, gateway: Self.address(10, 0, 0, 1))
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: other) == nil)
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: other + Self.route()) == "192.168.2.1")
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: Self.route() + other) == "192.168.2.1")
    }

    @Test("Two default routes that disagree name no gateway")
    func competingDefaultRoutesNameNoGateway() {
        let other = Self.route(gateway: Self.address(10, 0, 0, 1))
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: Self.route() + other) == nil)
        // The same gateway twice is one gateway.
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: Self.route() + Self.route()) == "192.168.2.1")
    }

    @Test("A default route with no netmask in its message cannot be told from a narrower one")
    func defaultRouteWithoutANetmaskNamesNoGateway() {
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: Self.route(netmask: nil)) == nil)
    }

    @Test("A default route whose gateway is not an IPv4 address names no gateway")
    func defaultRouteThroughALinkNamesNoGateway() {
        let link = Self.route(gateway: Self.address(0, 0, 0, 0, family: UInt8(AF_LINK)))
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: link) == nil)
    }

    @Test("Gateway routes with no default route among them, or none at all, name no gateway")
    func noDefaultRouteNamesNoGateway() {
        let subnet = Self.route(destination: Self.address(10, 1, 0, 0), netmask: [7, 0, 0, 0, 255, 255, 0, 0])
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: subnet) == nil)
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: []) == nil)
    }

    @Test("Messages that do not add up name no gateway, even after a good default route")
    func malformedRoutingMessagesNameNoGateway() {
        let good = Self.route()
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: [1, 2, 3]) == nil)
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: Array(good.dropLast())) == nil)
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: good + [UInt8](repeating: 0, count: 256)) == nil)
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: good + [1, 2, 3]) == nil)
        // A netmask that says it is longer than the message.
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: Self.route(netmask: [200, 0, 0, 0])) == nil)
    }

    /// This machine's own table, read once, through the same parser. The host may be offline,
    /// IPv6-only, behind a VPN or unable to read the table: naming no gateway is a valid
    /// answer. What it names must be an IPv4 address, and the same bytes cut short name none.
    @Test("This machine's routing table names an IPv4 gateway or none")
    func thisMachinesRoutingTable() {
        guard let routes = NetworkUtilities.routingTable([CTL_NET, AF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_GATEWAY]),
              !routes.isEmpty else { return }
        if let gateway = NetworkUtilities.routedGateway(inGatewayRoutes: routes) {
            #expect(NetworkUtilities.ipv4ToUInt32(gateway) != nil)
        }
        #expect(NetworkUtilities.routedGateway(inGatewayRoutes: Array(routes.dropLast())) == nil)
    }
}
