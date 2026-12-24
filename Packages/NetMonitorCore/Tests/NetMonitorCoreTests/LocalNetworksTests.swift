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

    /// The link-local IPv6 network every interface has.
    static let linkLocal6 = Record(family: AF_INET6, address: ipv6("fe80::1c2d:3e4f:5a6b:7c8d"), netmask: mask(64))
    /// A private Wi-Fi network alone: nothing public is local to it.
    static let home = NetworkUtilities.LocalNetworks(records: [wifi, linkLocal6])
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

    private static func ipv4Record(_ netmask: [UInt8]) -> NetworkFixtures.Record {
        NetworkFixtures.Record(family: AF_INET, address: NetworkFixtures.ipv4("8.8.4.20"), netmask: netmask)
    }

    @Test("a tunnel's record gives a tunnel's address", arguments: [true, false])
    func tunnelIsKept(isTunnel: Bool) {
        var record = Fixtures.wifi
        record.isTunnel = isTunnel

        #expect(Networks(records: [record]).ipv4.map(\.isTunnel) == [isTunnel])
    }

    @Test("an IPv4 netmask of ones then zeros is read", arguments: [
        0x0000_0000, 0x8000_0000, 0xFFFF_FF00, 0xFFFF_FF80, 0xFFFF_FFFE, 0xFFFF_FFFF
    ] as [UInt32])
    func contiguousIPv4Netmask(value: UInt32) {
        let networks = Networks(records: [Self.ipv4Record((0 ..< 4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) })])

        #expect(!networks.isIPv4Incomplete)
        #expect(networks.ipv4.map(\.netmask) == [value])
    }

    /// 255.0.255.0 would put 8.8.4.9 outside 8.8.4.20's network though it may be a neighbour.
    @Test("an IPv4 netmask with a gap leaves every IPv4 address possibly local, beside a good interface or alone", arguments: [
        [255, 0, 255, 0], [0, 255, 0, 0], [255, 255, 255, 1], [255, 255, 0, 255], [0, 0, 0, 1], [255, 255, 255], [255, 255, 255, 0, 0]
    ] as [[UInt8]], [true, false])
    func gappedIPv4NetmaskIsIncomplete(netmask: [UInt8], hasAGoodInterface: Bool) {
        let networks = Networks(records: (hasAGoodInterface ? [NetworkFixtures.wifi] : []) + [Self.ipv4Record(netmask)])

        #expect(networks.isIPv4Incomplete)
        #expect(networks.holds(LinkFixtures.address("8.8.4.20")))
        #expect(networks.mayHold("8.8.4.9"))
        #expect(networks.mayHold("8.8.8.8"))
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

    // MARK: - A family with nothing listed

    /// A list with no network of a family doesn't show the device has none: an interface
    /// may not have been listed. Nothing of that family is called elsewhere.
    @Test("with no network of a family listed, every address of that family may be local")
    func familyWithNothingListedIsUnknown() {
        let onlyIPv6 = Networks(records: [Fixtures.wifi6])
        let onlyIPv4 = Networks(records: [Fixtures.wifi])

        #expect(onlyIPv6.mayHold("8.8.8.8"))
        #expect(onlyIPv6.mayHold("64:ff9b::808:808"))
        #expect(!onlyIPv6.mayHold("2606:4700:11::9"))
        #expect(onlyIPv4.mayHold("2606:4700:4700::1111"))
        #expect(!onlyIPv4.mayHold("8.8.8.8"))
        #expect(Networks(records: []).mayHold("8.8.8.8"))
    }

    // MARK: - Socket addresses as the system gives them

    private static let wholeIPv4: [UInt8] = [16, UInt8(AF_INET), 0, 0, 192, 168, 1, 20] + [UInt8](repeating: 0, count: 8)
    private static let wholeIPv6: [UInt8] = [28, UInt8(AF_INET6), 0, 0, 0, 0, 0, 0] + NetworkFixtures.ipv6("2606:4700:10::5") + [0, 0, 0, 0]

    @Test("an address is read from a whole socket address of its family")
    func wholeSocketAddressIsRead() {
        #expect(Networks.addressBytes(Self.wholeIPv4, family: AF_INET) == [192, 168, 1, 20])
        #expect(Networks.addressBytes(Self.wholeIPv6, family: AF_INET6) == NetworkFixtures.ipv6("2606:4700:10::5"))
        // 8 bytes hold an IPv4 address and 24 an IPv6 one, when the length byte says so.
        #expect(Networks.addressBytes([8] + Self.wholeIPv4[1 ..< 8], family: AF_INET) == [192, 168, 1, 20])
        #expect(Networks.addressBytes([24] + Self.wholeIPv6[1 ..< 24], family: AF_INET6) == NetworkFixtures.ipv6("2606:4700:10::5"))
    }

    @Test("an address is not read from a socket address that is cut short, mislabelled or of another family", arguments: [
        "cut short", "empty", "length byte says more", "length byte says less", "other family"
    ])
    func malformedSocketAddressIsNotRead(fault: String) {
        var ipv4 = Self.wholeIPv4
        var ipv6 = Self.wholeIPv6
        switch fault {
        case "cut short": (ipv4, ipv6) = ([7] + ipv4[1 ..< 7], [23] + ipv6[1 ..< 23])
        case "empty": (ipv4, ipv6) = ([], [])
        case "length byte says more": (ipv4[0], ipv6[0]) = (28, 40)
        case "length byte says less": (ipv4[0], ipv6[0]) = (8, 24)
        default: (ipv4[1], ipv6[1]) = (UInt8(AF_INET6), UInt8(AF_INET))
        }

        #expect(Networks.addressBytes(ipv4, family: AF_INET) == nil)
        #expect(Networks.addressBytes(ipv6, family: AF_INET6) == nil)
    }

    // MARK: - This device's own addresses on a loopback interface

    /// Synthetic (from the code, not a reproduced case): a public address added to a
    /// loopback interface, with a netmask that would cover its neighbours.
    private static let alias4 = NetworkFixtures.Record(
        family: AF_INET, address: NetworkFixtures.ipv4("8.8.4.77"), netmask: [255, 255, 255, 0], isLoopback: true
    )
    private static let alias6 = NetworkFixtures.Record(
        family: AF_INET6, address: NetworkFixtures.ipv6("2606:4700:20::7"), netmask: NetworkFixtures.mask(64), isLoopback: true
    )

    @Test("an address on a loopback interface is held; its netmask covers nothing else, and it is no network")
    func loopbackAliasIsHeldAlone() {
        let networks = Networks(records: [Fixtures.wifi, Fixtures.wifi6, Self.alias4, Self.alias6])

        #expect(networks.mayHold("8.8.4.77"))
        #expect(networks.mayHold("2606:4700:20::7"))
        #expect(networks.mayHold("64:ff9b::808:44d"))
        #expect(!networks.mayHold("8.8.4.78"))
        #expect(!networks.mayHold("2606:4700:20::8"))
        #expect(networks.ipv4.count == 1)
        #expect(networks.ipv6.count == 1)
        #expect(!networks.isIPv4Incomplete)
        #expect(!networks.isIPv6Incomplete)
    }

    @Test("loopback addresses alone are not a network: the family still has nothing listed")
    func loopbackAloneListsNoNetwork() {
        let networks = Networks(records: [Self.alias4, Self.alias6])

        #expect(networks.mayHold("8.8.8.8"))
        #expect(networks.mayHold("2606:4700:4700::1111"))
    }

    @Test("a loopback address that can't be read leaves its family unread")
    func unreadLoopbackAddressIsIncomplete() {
        var bad = Self.alias4
        bad.address = []

        #expect(Networks(records: [Fixtures.wifi, bad]).isIPv4Incomplete)
    }

    @Test("a loopback address is never elsewhere, and is not proven one hop away")
    func loopbackAliasIsPossiblyLocal() {
        let networks = Networks(records: [Fixtures.wifi, Self.alias4])
        let evidence = LinkEvidence(
            interfaces: networks.ipv4, source: LinkFixtures.address("8.8.4.77"), gatewayRoutes: [LinkFixtures.defaultRoute],
            ownAddresses: networks.ownIPv4
        )

        #expect(evidence.standing(of: "8.8.4.77") == .possiblyLocal)
        #expect(evidence.standing(of: "8.8.4.78") == .elsewhere)
        #expect(evidence.standing(of: "127.0.0.1") == .onLink)
    }

    /// Synthetic: no such interface has been seen. Its family can't be known, so it could
    /// be an unread network of either.
    @Test("an interface whose address is too short to name its family leaves both families unread")
    func addressWithNoFamilyIsIncomplete() {
        let nameless = NetworkFixtures.Record(family: AF_UNSPEC, address: [], netmask: nil)
        let networks = Networks(records: [Fixtures.wifi, Fixtures.wifi6, nameless])

        #expect(networks.isIPv4Incomplete)
        #expect(networks.isIPv6Incomplete)
        #expect(networks.mayHold("8.8.8.8"))
        #expect(networks.mayHold("2606:4700:4700::1111"))
    }

    /// Seen on this Mac: an IPv6 tunnel's far end is a socket address of length 0.
    @Test("a far end of no length is no far end; one that has bytes but can't be read is unread")
    func farEndOfNoLengthIsAbsent() {
        #expect(Networks.peerBytes([], family: AF_INET6) == nil)
        #expect(Networks.peerBytes([], family: AF_INET) == nil)
        #expect(Networks.peerBytes(Self.wholeIPv4, family: AF_INET) == [192, 168, 1, 20])
        #expect(Networks.peerBytes(Self.wholeIPv4, family: AF_INET6)?.isEmpty == true)
        #expect(Networks.peerBytes([2, 0], family: AF_INET6)?.isEmpty == true)
    }

    /// Darwin can cut an interface netmask short after its last set byte: IPv4 netmasks
    /// of 6, 7 and 8 bytes were read on a Mac. The family byte isn't relied on.
    @Test("a netmask is read whole or cut short, the missing bytes as zero")
    func compactNetmaskIsRead() {
        let whole = [16, UInt8(AF_INET), 0, 0, 255, 255, 255, 0] + [UInt8](repeating: 0, count: 8)
        let whole6 = [28, 30, 0, 0, 0, 0, 0, 0] + NetworkFixtures.mask(64) + [0, 0, 0, 0]
        #expect(Networks.netmaskBytes(whole, family: AF_INET) == [255, 255, 255, 0])
        #expect(Networks.netmaskBytes([7, 0, 0, 0, 255, 255, 255], family: AF_INET) == [255, 255, 255, 0])
        #expect(Networks.netmaskBytes([6, 0xFF, 0, 0, 255, 255], family: AF_INET) == [255, 255, 0, 0])
        #expect(Networks.netmaskBytes([5, 0, 0, 0, 255], family: AF_INET) == [255, 0, 0, 0])
        #expect(Networks.netmaskBytes([], family: AF_INET) == [0, 0, 0, 0])
        #expect(Networks.netmaskBytes([16, 0, 0, 0, 0, 0, 0, 0] + [UInt8](repeating: 255, count: 8), family: AF_INET6) == NetworkFixtures.mask(64))
        #expect(Networks.netmaskBytes(whole6, family: AF_INET6) == NetworkFixtures.mask(64))
    }

    @Test("a netmask longer than a socket address of its family, or with a wrong length byte, is not read")
    func overlongNetmaskIsNotRead() {
        #expect(Networks.netmaskBytes([17] + [UInt8](repeating: 255, count: 16), family: AF_INET) == nil)
        #expect(Networks.netmaskBytes([29] + [UInt8](repeating: 255, count: 28), family: AF_INET6) == nil)
        #expect(Networks.netmaskBytes([16, 0, 0, 0, 255, 255, 255], family: AF_INET) == nil)
    }

    /// What `current()` makes of an interface whose address or far end can't be read: the
    /// record is kept with no bytes, and its family is unread.
    @Test("an interface whose address or far end can't be read leaves its family unread", arguments: [AF_INET, AF_INET6], [true, false])
    func unreadAddressIsIncomplete(family: Int32, isThePeer: Bool) {
        let good = family == AF_INET ? Fixtures.wifi : Fixtures.wifi6
        var bad = good
        bad.isPointToPoint = true
        if isThePeer {
            bad.peer = []
        } else {
            bad.address = []
        }
        let networks = Networks(records: [Fixtures.wifi, Fixtures.wifi6, bad])

        #expect(networks.isIPv4Incomplete == (family == AF_INET))
        #expect(networks.isIPv6Incomplete == (family == AF_INET6))
        #expect(networks.mayHold(family == AF_INET ? "8.8.8.8" : "2606:4700:4700::1111"))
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
        // Loopback interfaces are read: their addresses are this device's own.
        #expect(networks.ownIPv4.contains(0x7F00_0001))
        #expect(networks.ownIPv6.contains([UInt8](repeating: 0, count: 15) + [1]))
        #expect(NetworkUtilities.gatewayRoutes() != nil)
    }
}
