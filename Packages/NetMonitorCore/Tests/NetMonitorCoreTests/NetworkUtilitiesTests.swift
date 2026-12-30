import Foundation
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

// MARK: - Default route (#974)

/// A made-up routing message each, never the real table.
struct DefaultRouteTests {
    private func router(_ address: String, netmask: [UInt8]?, on interface: UInt16 = 0, askedFor wanted: UInt32? = nil) -> String? {
        let message = LinkFixtures.routeMessage(
            flags: LinkFixtures.up | LinkFixtures.gateway, destination: "0.0.0.0", router: address, netmask: netmask, interface: interface
        )
        return message.withUnsafeBytes { bytes in
            bytes.baseAddress.flatMap {
                NetworkUtilities.defaultGateway(
                    fromRouteMessage: $0, messageLength: bytes.count, headerSize: NetworkUtilities.routeMessageHeaderSize, interface: wanted
                )
            }
        }
    }

    /// An empty netmask comes with length 0 (then the next address follows), with a length and only
    /// zeros, or not at all.
    @Test(arguments: [[0, 0, 0, 0], [0, 0, 0, 0, 16, 2, 0, 0], [7, 0, 0, 0, 0, 0, 0, 0], nil] as [[UInt8]?])
    func theDefaultRouteGivesItsRouter(netmask: [UInt8]?) {
        #expect(router("192.0.2.1", netmask: netmask) == "192.0.2.1")
    }

    /// OpenVPN takes all traffic with `0/1` and `128/1`, and leaves the default route in place.
    @Test(arguments: [[5, 0, 0, 0, 0x80], [8, 0, 0, 0, 0x80, 0, 0, 0]] as [[UInt8]])
    func aVPNsHalfOfTheInternetIsNotTheDefaultRoute(netmask: [UInt8]) {
        #expect(router("198.51.100.1", netmask: netmask) == nil)
    }

    /// Ethernet or a VPN can have a default route of its own, listed before Wi-Fi's (#968).
    @Test func askedForWiFisDefaultRouteAnotherInterfacesIsPassedOver() {
        let (ethernet, wifi, vpn): (UInt16, UInt16, UInt16) = (6, 15, 22)
        #expect(router("198.51.100.1", netmask: [0, 0, 0, 0], on: ethernet, askedFor: UInt32(wifi)) == nil)
        #expect(router("203.0.113.1", netmask: [0, 0, 0, 0], on: vpn, askedFor: UInt32(wifi)) == nil)
        #expect(router("192.0.2.1", netmask: [0, 0, 0, 0], on: wifi, askedFor: UInt32(wifi)) == "192.0.2.1")
    }

    /// The router found in a made-up table with these default routes, in this order; nil as `router` is a link address.
    private func router(in table: [(interface: String?, router: String?)], askedFor wanted: UInt32? = nil) -> String? {
        let dump = table.enumerated().flatMap { index, route in
            var message = LinkFixtures.routeMessage(
                flags: LinkFixtures.up | LinkFixtures.gateway, destination: "0.0.0.0", router: route.router ?? "0.0.0.0",
                netmask: [0, 0, 0, 0], interface: UInt16(index + 1)
            )
            if route.router == nil {
                message[NetworkUtilities.routeMessageHeaderSize + 17] = UInt8(AF_LINK)
            }
            return message
        }
        return NetworkUtilities.defaultGateway(fromRoutingTable: dump, interface: wanted) { table[Int($0) - 1].interface }
    }

    /// A VPN with a default route of its own is listed before the LAN's, and an iPhone's cellular can be too (#984).
    @Test(arguments: ["utun4", "ipsec0", "ppp0", "tun0", "tap0", "pdp_ip0"])
    func theLANsRouterIsFoundBehindAnother(interface: String) {
        #expect(router(in: [(interface, "198.51.100.1"), ("en0", "192.0.2.1")]) == "192.0.2.1")
        #expect(router(in: [("utun9", "203.0.113.1"), (interface, "198.51.100.1"), ("en0", "192.0.2.1")]) == "192.0.2.1")
        #expect(router(in: [(interface, "198.51.100.1"), ("utun9", "203.0.113.1")]) == "198.51.100.1")
        #expect(router(in: [(interface, "198.51.100.1"), ("en0", "192.0.2.1")], askedFor: 1) == "198.51.100.1")
    }

    @Test(arguments: ["en6", "bridge0", "vlan0", "bond0"])
    func theFirstOfTwoLANsStaysTheRouter(interface: String) {
        #expect(router(in: [(interface, "203.0.113.1"), ("en0", "192.0.2.1")]) == "203.0.113.1")
        #expect(router(in: [("utun4", nil), (interface, "203.0.113.1")]) == "203.0.113.1")
    }

    /// Passed over but never dropped: a reject can have expired. Interface 1 is a VPN's, the others are LANs'.
    @Test(arguments: [LinkFixtures.host, 0x8, 0x1000]) func aHostRejectOrBlackholeRouteIsOnlyTheFallback(flag: Int32) {
        func router(_ routes: [(on: UInt16, flag: Int32)], askedFor wanted: UInt32? = nil) -> String? {
            let dump = routes.enumerated().flatMap { index, route in
                LinkFixtures.routeMessage(
                    flags: LinkFixtures.up | LinkFixtures.gateway | route.flag, destination: "0.0.0.0", router: "192.0.2.\(index + 1)",
                    netmask: nil, interface: route.on
                )
            }
            return NetworkUtilities.defaultGateway(fromRoutingTable: dump, interface: wanted) { $0 == 1 ? "utun4" : "en\($0)" }
        }
        #expect(router([(1, 0), (2, flag)]) == "192.0.2.1")
        #expect(router([(2, flag), (1, 0)]) == "192.0.2.1")
        #expect(router([(2, flag), (3, 0)]) == "192.0.2.2")
        #expect(router([(2, flag), (2, 0)], askedFor: 2) == "192.0.2.1") // a named interface, as before
    }

    @Test func anInterfaceThatIsGoneIsPassedOver() {
        #expect(router(in: [("utun4", "198.51.100.1"), (nil, "203.0.113.1")]) == "198.51.100.1")
        #expect(router(in: [("utun4", "198.51.100.1"), (nil, "203.0.113.1"), ("en0", "192.0.2.1")]) == "192.0.2.1")
    }

    @Test func anInterfaceIsNamedByItsIndex() {
        #expect(NetworkUtilities.interfaceName(at: if_nametoindex("lo0")) == "lo0")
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
}
