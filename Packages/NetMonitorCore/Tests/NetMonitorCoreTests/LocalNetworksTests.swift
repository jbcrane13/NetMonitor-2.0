import Foundation
import Testing
@testable import NetMonitorCore

/// Interface records as the system lists them, for the tests of what is on this device's networks.
enum NetworkFixtures {
    typealias Record = NetworkUtilities.InterfaceRecord

    /// The 16 bytes of an IPv6 netmask of `prefix` bits.
    static func mask(_ prefix: Int) -> [UInt8] {
        (0 ..< 16).map { index in
            let bits = min(8, max(0, prefix - index * 8))
            return bits == 0 ? 0 : UInt8(truncatingIfNeeded: 0xFF << (8 - bits))
        }
    }

    static func ipv6(_ address: String) -> [UInt8] {
        NetworkUtilities.ipv6Bytes(address) ?? []
    }

    static func ipv4(_ address: String) -> [UInt8] {
        address.split(separator: ".").map { UInt8($0) ?? 0 }
    }

    /// Private Wi-Fi: 192.168.1.20/24.
    static let wifi = Record(family: AF_INET, address: ipv4("192.168.1.20"), netmask: [255, 255, 255, 0])
    /// The same Wi-Fi's IPv6 network, numbered from public space: 2606:4700:10::5/64.
    static let wifi6 = Record(family: AF_INET6, address: ipv6("2606:4700:10::5"), netmask: mask(64))
    /// A tunnel numbered from public space whose netmask the system didn't give.
    static let unreadTunnel = Record(family: AF_INET, address: ipv4("8.8.4.2"), netmask: nil, peer: ipv4("8.8.4.1"), isPointToPoint: true)
    /// An IPv6 interface whose netmask has a gap.
    static let gappedMask6 = Record(family: AF_INET6, address: ipv6("2606:4700:20::5"), netmask: [0xFF, 0xFF, 0, 0xFF] + mask(0).dropLast(4))

    /// A private Wi-Fi network alone: nothing public is local to it.
    static let home = NetworkUtilities.LocalNetworks(records: [wifi])
}

/// What is on one of this device's networks, read from interface records (#747 round 7).
@Suite("local networks (#747)")
struct LocalNetworksTests {
    private typealias Networks = NetworkUtilities.LocalNetworks
    private typealias Fixtures = NetworkFixtures

    // MARK: - The netmask decoder

    @Test("an IPv6 netmask stands for its leading one bits", arguments: [0, 1, 7, 8, 48, 60, 63, 64, 65, 72, 120, 127, 128])
    func prefixLengthOfANetmask(prefix: Int) {
        #expect(Networks.prefixLength(ofNetmask: Fixtures.mask(prefix)) == prefix)
    }

    /// `bytes`, then zeros up to `count`.
    private static func padded(_ bytes: [UInt8], to count: Int = 16) -> [UInt8] {
        bytes + [UInt8](repeating: 0, count: max(0, count - bytes.count))
    }

    private static let malformedNetmasks: [[UInt8]] = [
        padded([0xFF, 0xFF, 0, 0xFF]),
        padded([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F]),
        padded([0xF0, 0x0F]),
        padded([0xFF, 0xA0]),
        [UInt8](repeating: 0, count: 15) + [1],
        [255, 255, 255, 0],
        [UInt8](repeating: 0xFF, count: 17),
        []
    ]

    @Test("a malformed IPv6 netmask has no prefix length", arguments: malformedNetmasks)
    func malformedNetmaskHasNoPrefix(netmask: [UInt8]) {
        #expect(Networks.prefixLength(ofNetmask: netmask) == nil)
    }

    // MARK: - Networks from records

    /// The whole /64 is this device's network: a neighbour anywhere in it is local.
    @Test("a /64 interface holds every address of its /64, and no other")
    func slash64HoldsItsNeighbours() {
        let networks = Networks(records: [Fixtures.wifi, Fixtures.wifi6])

        #expect(networks.ipv6.map(\.prefixLength) == [64])
        #expect(networks.mayHold("2606:4700:10::9"))
        #expect(networks.mayHold("2606:4700:10:0:ffff::1"))
        #expect(networks.mayHold("2606:4700:10:0:8000::1"))
        #expect(!networks.mayHold("2606:4700:10:1::1"))
        #expect(!networks.mayHold("2606:4700:11::9"))
        #expect(!networks.isIPv4Incomplete && !networks.isIPv6Incomplete)
    }

    @Test("a /128 interface holds only itself; a /65 holds half of the /64")
    func otherPrefixLengths() {
        let host = Networks(records: [Fixtures.wifi, .init(family: AF_INET6, address: Fixtures.ipv6("2606:4700:10::5"), netmask: Fixtures.mask(128))])
        let half = Networks(records: [Fixtures.wifi, .init(family: AF_INET6, address: Fixtures.ipv6("2606:4700:10::5"), netmask: Fixtures.mask(65))])

        #expect(host.ipv6.map(\.prefixLength) == [128])
        #expect(host.mayHold("2606:4700:10::5"))
        #expect(!host.mayHold("2606:4700:10::6"))
        #expect(half.ipv6.map(\.prefixLength) == [65])
        #expect(half.mayHold("2606:4700:10:0:7fff::1"))
        #expect(!half.mayHold("2606:4700:10:0:8000::1"))
    }

    /// One interface the system described in full, one it didn't. The second's network is
    /// unknown, so the first can't show that an address is outside all of them.
    @Test("an IPv4 interface with no netmask keeps its address and peer, and leaves every IPv4 address possibly local")
    func unreadIPv4NetmaskIsIncomplete() {
        let networks = Networks(records: [Fixtures.wifi, Fixtures.wifi6, Fixtures.unreadTunnel])

        #expect(networks.isIPv4Incomplete)
        #expect(!networks.isIPv6Incomplete)
        #expect(networks.holds(LinkFixtures.address("8.8.4.2")))
        #expect(networks.holds(LinkFixtures.address("8.8.4.1")))
        #expect(networks.mayHold("8.8.4.9"))
        #expect(networks.mayHold("8.8.8.8"))
        // The IPv6 list is whole, so it still shows what is outside it.
        #expect(!networks.mayHold("2606:4700:11::9"))
    }

    @Test("an IPv6 interface with a malformed or missing netmask leaves every IPv6 address possibly local", arguments: [true, false])
    func unreadIPv6NetmaskIsIncomplete(isMissing: Bool) {
        var bad = Fixtures.gappedMask6
        if isMissing {
            bad.netmask = nil
        }
        let networks = Networks(records: [Fixtures.wifi, Fixtures.wifi6, bad])

        #expect(networks.isIPv6Incomplete)
        #expect(!networks.isIPv4Incomplete)
        #expect(networks.ipv6.count == 2)
        #expect(networks.mayHold("2606:4700:20::5"))
        #expect(networks.mayHold("2606:4700:4700::1111"))
        #expect(!networks.mayHold("8.8.8.8"))
    }

    /// With an interface unread, nothing is proven one hop away and nothing is elsewhere.
    @Test("link evidence from an incomplete list proves nothing", arguments: ["192.168.1.40", "8.8.4.1", "8.8.8.8"])
    func incompleteListProvesNothing(target: String) {
        let networks = Networks(records: [Fixtures.wifi, Fixtures.unreadTunnel])
        let evidence = LinkEvidence(
            interfaces: networks.ipv4, source: LinkFixtures.wifi.address, gatewayRoutes: [LinkFixtures.defaultRoute],
            isInventoryIncomplete: networks.isIPv4Incomplete
        )

        #expect(evidence.standing(of: target) == .possiblyLocal)
    }

    // MARK: - NAT64

    /// 64:ff9b::/96 stands for an IPv4 address (RFC 6052), and is global only when that
    /// address is. 64:ff9b:1::/48 is for local use (RFC 8215).
    @Test("a NAT64 address is as global as the IPv4 address inside it", arguments: [
        ("64:ff9b::c0a8:101", false), ("64:ff9b::a00:1", false), ("64:ff9b::6440:1", false), ("64:ff9b::7f00:1", false),
        ("64:ff9b::a9fe:1", false), ("64:ff9b::c058:6302", false), ("64:ff9b::", false), ("64:ff9b::ffff:ffff", false),
        ("64:ff9b::808:808", true), ("64:ff9b::c000:9", true), ("64:ff9b::101:101", true),
        ("64:ff9b:1::808:808", false), ("64:ff9a:ffff:ffff:ffff:ffff:808:808", false), ("64:ff9b:0:0:0:1:808:808", false)
    ])
    func nat64FollowsItsIPv4Address(address: String, isGlobal: Bool) {
        #expect(NetworkUtilities.isGlobalAddress(address) == isGlobal)
    }

    @Test("a NAT64 address of a host on this device's IPv4 network may be local")
    func nat64OfALocalHostMayBeLocal() {
        let publicLAN = Networks(records: [.init(family: AF_INET, address: Fixtures.ipv4("8.8.4.20"), netmask: [255, 255, 255, 0]), Fixtures.wifi6])

        #expect(publicLAN.mayHold("64:ff9b::808:409"))
        #expect(!publicLAN.mayHold("64:ff9b::808:808"))
    }

    // MARK: - This host

    /// The rules above refuse a list they can't read in full. This host's own list must
    /// read in full, or they would switch the remote route and the map off everywhere.
    @Test("this host's interfaces read in full", .enabled(if: ProcessInfo.processInfo.environment["NETMONITOR_LIVE_TESTS"] == "1"))
    func thisHostReadsInFull() {
        let networks = Networks.current()

        #expect(!networks.ipv4.isEmpty)
        #expect(!networks.isIPv4Incomplete)
        #expect(!networks.isIPv6Incomplete)
        #expect(networks.ipv6.isEmpty || networks.ipv6.contains { $0.prefixLength == 64 })
        #expect(!networks.mayHold("192.0.2.1"))
        #expect(NetworkUtilities.gatewayRoutes() != nil)
    }
}
