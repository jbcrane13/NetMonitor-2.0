import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore

/// A traced hop on this device's own network is shown, but its address is never sent to the
/// geolocation provider (#747 round 5). Every request goes to a per-session stub.
@Suite("geolocation keeps local addresses on the device (#747)")
struct GeoLocationPrivacyTests {

    private typealias Networks = NetworkUtilities.LocalNetworks

    /// A device on an ordinary private Wi-Fi network.
    private static let home = NetworkFixtures.home

    /// A device on a LAN numbered from public space (8.8.4.20/24, 2606:4700:10::5/64), with a
    /// tunnel whose far end has a public address too.
    private static let publicLAN = Networks(
        ipv4: [
            NetworkUtilities.InterfaceAddress(address: LinkFixtures.address("8.8.4.20"), netmask: 0xFFFF_FF00),
            NetworkUtilities.InterfaceAddress(
                address: LinkFixtures.address("10.8.0.2"), netmask: .max, peer: LinkFixtures.address("9.9.9.9"), isPointToPoint: true
            )
        ],
        ipv6: [
            NetworkUtilities.IPv6Network(address: NetworkUtilities.ipv6Bytes("2606:4700:10::5") ?? [], prefixLength: 64),
            NetworkUtilities.IPv6Network(
                address: NetworkUtilities.ipv6Bytes("fd00::2") ?? [], prefixLength: 128, peer: NetworkUtilities.ipv6Bytes("2606:4700:99::1")
            )
        ]
    )

    /// A geolocation service on `networks` whose session counts what it is asked.
    private static func service(on networks: Networks = home) -> (service: GeoLocationService, requests: @Sendable () -> [String]) {
        let urls = Mutex<[String]>([])
        let session = MockURLProtocol.makeSession { request in
            urls.withLock { $0.append(request.url?.absoluteString ?? "") }
            let body = #"{"status":"success","country":"Testland","countryCode":"TL","region":"T","city":"Test","lat":1,"lon":2}"#
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200, httpVersion: nil, headerFields: nil)
            return (response ?? HTTPURLResponse(), Data(body.utf8))
        }
        return (GeoLocationService(session: session, networks: { networks }), { urls.withLock { $0 } })
    }

    @Test("an address that isn't on the public internet is not sent to the provider", arguments: [
        "127.0.0.1", "10.0.0.1", "172.16.5.1", "172.31.255.254", "192.168.1.1", "169.254.10.20", "100.64.0.9", "100.127.255.254",
        "0.0.0.0", "192.0.0.8", "192.0.0.1", "192.0.0.171", "192.88.99.2", "192.0.2.1",
        "198.18.0.1", "198.51.100.7", "203.0.113.9", "224.0.0.251", "240.0.0.1", "255.255.255.255",
        "::1", "::", "fe80::1", "fe80::1%en0", "fd12:3456:789a::1", "ff02::fb", "2001:db8::1",
        "2001::1", "2001:2::1", "2001:10::1", "2002:c0a8:101::1", "3fff::1", "5f00::1", "100::1", "64:ff9b:1::1",
        "64:ff9b::c0a8:101", "64:ff9b::a00:1", "64:ff9b::6440:1", "64:ff9b::7f00:1",
        "::ffff:192.168.1.1", "::ffff:10.0.0.1", "::ffff:8.8.8.8", "2606:4700:4700::1111%en0",
        " 192.168.1.1 ", "localhost", "printer.local", "router"
    ])
    func localAddressIsNotSent(address: String) async {
        let (service, requests) = Self.service()

        await #expect(throws: (any Error).self) {
            _ = try await service.lookup(ip: address)
        }
        #expect(requests().isEmpty)
    }

    @Test("a public address is still looked up", arguments: [
        "8.8.8.8", "1.1.1.1", "172.15.0.1", "172.32.0.1", "100.63.0.1", "100.128.0.1", "192.167.1.1", "169.253.1.1", "223.255.255.1",
        "192.0.0.9", "192.0.0.10", "192.88.99.1", "192.31.196.1", "192.175.48.1",
        "2606:4700:4700::1111", "64:ff9b::808:808", "64:ff9b::c000:9", "2001:1::1", "2001:3::1", "2001:4:112::1", "2001:20::1", "2001:30::1", "2620:4f:8000::1"
    ])
    func publicAddressIsLookedUp(address: String) async throws {
        let (service, requests) = Self.service()

        let location = try await service.lookup(ip: address)

        #expect(location.country == "Testland")
        #expect(requests().count == 1)
    }

    // MARK: - Round 6: a global address on one of this device's own networks

    /// A LAN numbered from public space, and a tunnel's far end: the destination a one-hop
    /// trace shows, and any hop on the way out, are as local as a private address.
    @Test("a public-numbered address on one of this device's networks is not sent to the provider", arguments: [
        "8.8.4.9", "8.8.4.1", "8.8.4.20", "9.9.9.9", "2606:4700:10::9", "2606:4700:10:0:ffff::1", "2606:4700:99::1"
    ])
    func globalAddressOnALocalNetworkIsNotSent(address: String) async {
        let (service, requests) = Self.service(on: Self.publicLAN)

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: address)
        }
        #expect(requests().isEmpty)
    }

    @Test("an address outside those networks is still looked up from that device", arguments: [
        "8.8.5.9", "8.8.8.8", "9.9.9.8", "2606:4700:11::9", "2606:4700:4700::1111"
    ])
    func remoteAddressIsLookedUpFromAPublicLAN(address: String) async throws {
        let (service, requests) = Self.service(on: Self.publicLAN)

        _ = try await service.lookup(ip: address)

        #expect(requests().count == 1)
    }

    /// Not knowing this device's networks is not knowing an address is remote.
    @Test("with no network listed, nothing is sent", arguments: ["8.8.8.8", "2606:4700:4700::1111"])
    func unknownNetworksSendNothing(address: String) async {
        let (service, requests) = Self.service(on: Networks(ipv4: []))

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: address)
        }
        #expect(requests().isEmpty)
    }

    /// An address that was looked up while remote is not answered from memory once local.
    @Test("a cached place is not given for an address that has become local")
    func cacheDoesNotOutliveLocality() async throws {
        let local = Mutex(false)
        let requests = Mutex(0)
        let session = MockURLProtocol.makeSession { request in
            requests.withLock { $0 += 1 }
            let body = #"{"status":"success","country":"Testland","countryCode":"TL","region":"T","city":"Test","lat":1,"lon":2}"#
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200, httpVersion: nil, headerFields: nil)
            return (response ?? HTTPURLResponse(), Data(body.utf8))
        }
        let service = GeoLocationService(session: session, networks: { local.withLock { $0 } ? Self.publicLAN : Self.home })
        _ = try await service.lookup(ip: "8.8.4.9")

        local.withLock { $0 = true }

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: "8.8.4.9")
        }
        #expect(requests.withLock { $0 } == 1)
    }

    // MARK: - Round 7: networks as the system lists them, and networks that change

    /// The networks are built from interface records with real netmask bytes, as the
    /// production reader builds them: a /64 neighbour is local wherever it sits in the /64.
    @Test("a neighbour on this device's /64, read from its netmask, is not sent to the provider", arguments: [
        "2606:4700:10::9", "2606:4700:10:0:ffff::1", "2606:4700:10:0:8000::1", "2606:4700:10:0:1::1"
    ])
    func neighbourOnADecodedNetworkIsNotSent(address: String) async {
        let (service, requests) = Self.service(on: Networks(records: [NetworkFixtures.wifi, NetworkFixtures.wifi6]))

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: address)
        }
        #expect(requests().isEmpty)
    }

    @Test("an address outside that /64 is still looked up", arguments: ["2606:4700:10:1::1", "2606:4700:4700::1111", "8.8.8.8"])
    func remoteOfADecodedNetworkIsLookedUp(address: String) async throws {
        let (service, requests) = Self.service(on: Networks(records: [NetworkFixtures.wifi, NetworkFixtures.wifi6]))

        _ = try await service.lookup(ip: address)

        #expect(requests().count == 1)
    }

    /// One interface read in full, one whose network the system didn't give: the list
    /// doesn't show that anything of that family is outside this device's networks.
    @Test("with an interface whose network can't be read, nothing of its family is sent", arguments: [
        ("8.8.4.1", false), ("8.8.4.9", false), ("8.8.8.8", false), ("64:ff9b::808:808", false),
        ("2606:4700:20::9", true), ("2606:4700:4700::1111", true)
    ])
    func incompleteListSendsNothing(address: String, isIPv6Unread: Bool) async {
        let unread = isIPv6Unread ? NetworkFixtures.gappedMask6 : NetworkFixtures.unreadTunnel
        let (service, requests) = Self.service(on: Networks(records: [NetworkFixtures.wifi, NetworkFixtures.wifi6, unread]))

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: address)
        }
        #expect(requests().isEmpty)
    }

    @Test("the family that was read in full is still looked up")
    func completeFamilyIsStillLookedUp() async throws {
        let (service, requests) = Self.service(on: Networks(records: [NetworkFixtures.wifi, NetworkFixtures.wifi6, NetworkFixtures.unreadTunnel]))

        _ = try await service.lookup(ip: "2606:4700:4700::1111")

        #expect(requests().count == 1)
    }

    /// A trace starts on a LAN numbered from public space; the device then moves to another
    /// network before a hop's place is asked for. The hop was local, and stays unasked.
    @Test("a hop that was local when the service was made is not sent after the network changes", arguments: [
        "8.8.4.9", "9.9.9.9", "2606:4700:10::9"
    ])
    func hopOfAnEarlierNetworkIsNotSent(address: String) async throws {
        let hasMoved = Mutex(false)
        let urls = Mutex<[String]>([])
        let session = MockURLProtocol.makeSession { request in
            urls.withLock { $0.append(request.url?.absoluteString ?? "") }
            let body = #"{"status":"success","country":"Testland","countryCode":"TL","region":"T","city":"Test","lat":1,"lon":2}"#
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200, httpVersion: nil, headerFields: nil)
            return (response ?? HTTPURLResponse(), Data(body.utf8))
        }
        let service = GeoLocationService(session: session, networks: { hasMoved.withLock { $0 } ? Self.home : Self.publicLAN })

        hasMoved.withLock { $0 = true }

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: address)
        }
        // The network changed under the trace, so nothing more is asked until the next one.
        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: "8.8.8.8")
        }
        #expect(urls.withLock { $0 }.isEmpty)
        let next = await service.beginTrace()
        _ = try await service.lookup(ip: "8.8.8.8", in: next)
        #expect(urls.withLock { $0 }.count == 1)
    }

    /// The service is made on private Wi-Fi, as the apps make it when the screen opens. The
    /// device joins a public-numbered LAN, where a hop is asked about, and leaves again.
    @Test("a network first seen at a lookup is remembered after the device leaves it")
    func networkSeenAtALookupIsRemembered() async throws {
        let isOnPublicLAN = Mutex(false)
        let urls = Mutex<[String]>([])
        let session = MockURLProtocol.makeSession { request in
            urls.withLock { $0.append(request.url?.absoluteString ?? "") }
            let body = #"{"status":"success","country":"Testland","countryCode":"TL","region":"T","city":"Test","lat":1,"lon":2}"#
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200, httpVersion: nil, headerFields: nil)
            return (response ?? HTTPURLResponse(), Data(body.utf8))
        }
        let service = GeoLocationService(session: session, networks: { isOnPublicLAN.withLock { $0 } ? Self.publicLAN : Self.home })
        isOnPublicLAN.withLock { $0 = true }
        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: "8.8.4.1")
        }

        isOnPublicLAN.withLock { $0 = false }

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: "8.8.4.9")
        }
        #expect(urls.withLock { $0 }.isEmpty)
    }

    // MARK: - Round 8: a network joined and left with no lookup in between

    private static func countingSession() -> (session: URLSession, requests: @Sendable () -> [String]) {
        let urls = Mutex<[String]>([])
        let session = MockURLProtocol.makeSession { request in
            urls.withLock { $0.append(request.url?.absoluteString ?? "") }
            let body = #"{"status":"success","country":"Testland","countryCode":"TL","region":"T","city":"Test","lat":1,"lon":2}"#
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200, httpVersion: nil, headerFields: nil)
            return (response ?? HTTPURLResponse(), Data(body.utf8))
        }
        return (session, { urls.withLock { $0 } })
    }

    /// The screen opens on private Wi-Fi (A). The device joins a LAN numbered from public
    /// space (B), a trace starts there and finds the LAN's router, and the device is back
    /// on A before the router's place is asked for. Nothing was looked up while on B.
    @Test("a hop found on a network the device has since left is not sent, though no lookup ran there", arguments: [true, false])
    func hopOfANetworkLeftBeforeAnyLookupIsNotSent(changesAreCounted: Bool) async {
        let (session, requests) = Self.countingSession()
        let isOnB = Mutex(false)
        let counter = JoinGeneration()
        let service = GeoLocationService(
            session: session, networks: { isOnB.withLock { $0 } ? Self.publicLAN : Self.home }, generation: counter
        )
        isOnB.withLock { $0 = true }
        if changesAreCounted { counter.advance() }
        let trace = await service.beginTrace()

        isOnB.withLock { $0 = false }
        if changesAreCounted { counter.advance() }

        for address in ["8.8.4.1", "8.8.4.9", "8.8.8.8"] {
            await #expect(throws: GeoLocationError.self) {
                _ = try await service.lookup(ip: address, in: trace)
            }
        }
        #expect(requests().isEmpty)
    }

    /// Round 10. The trace starts on A. The device moves to B, a LAN numbered from public
    /// space, and the change count misses it. The only hop asked about on B is private
    /// (B's router as a carrier-NAT or private address). Back on A, a hop inside B's
    /// public range is asked about: the private hop must have marked the change.
    @Test("a private hop looked up on another network marks the change, so a later public hop of that network is not sent", arguments: [
        "192.168.50.1", "100.64.0.1", "10.0.0.1", "fe80::1"
    ])
    func privateHopMarksTheChange(privateHop: String) async {
        let (session, requests) = Self.countingSession()
        let isOnB = Mutex(false)
        let service = GeoLocationService(session: session, networks: { isOnB.withLock { $0 } ? Self.publicLAN : Self.home })
        let trace = await service.beginTrace()

        isOnB.withLock { $0 = true }
        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: privateHop, in: trace)
        }
        isOnB.withLock { $0 = false }

        for address in ["8.8.4.9", "9.9.9.9", "8.8.8.8"] {
            await #expect(throws: GeoLocationError.self) {
                _ = try await service.lookup(ip: address, in: trace)
            }
        }
        #expect(requests().isEmpty)
    }

    /// Round 10. A public address on a loopback interface is this device's own.
    @Test("an address on a loopback interface is not sent, and its neighbours still are", arguments: [
        ("8.8.4.77", "8.8.4.78"), ("2606:4700:20::7", "2606:4700:20::8")
    ])
    func loopbackAliasIsNotSent(alias: String, neighbour: String) async throws {
        let alias4 = NetworkFixtures.Record(family: AF_INET, address: NetworkFixtures.ipv4("8.8.4.77"), netmask: [255, 255, 255, 0], isLoopback: true)
        let alias6 = NetworkFixtures.Record(
            family: AF_INET6, address: NetworkFixtures.ipv6("2606:4700:20::7"), netmask: NetworkFixtures.mask(64), isLoopback: true
        )
        let (service, requests) = Self.service(on: Networks(records: [NetworkFixtures.wifi, NetworkFixtures.wifi6, alias4, alias6]))

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: alias)
        }
        #expect(requests().isEmpty)
        _ = try await service.lookup(ip: neighbour)
        #expect(requests().count == 1)
    }

    /// Round 9. Trace 1 starts on B (a LAN numbered from public space) and finds B's
    /// router. The device goes back to A and trace 2 begins there. Only then does trace
    /// 1's lookup reach the service, as an untracked lookup task can. It is judged by the
    /// network trace 1 began on, not by trace 2's.
    @Test("a hop of an earlier trace, looked up after a newer trace began on another network, is not sent", arguments: [true, false])
    func lateLookupOfAnEarlierTraceIsNotSent(changesAreCounted: Bool) async throws {
        let (session, requests) = Self.countingSession()
        let isOnB = Mutex(true)
        let counter = JoinGeneration()
        let service = GeoLocationService(
            session: session, networks: { isOnB.withLock { $0 } ? Self.publicLAN : Self.home }, generation: counter
        )
        let earlier = await service.beginTrace()
        isOnB.withLock { $0 = false }
        if changesAreCounted { counter.advance() }
        let newer = await service.beginTrace()

        for address in ["8.8.4.1", "8.8.4.9", "8.8.8.8"] {
            await #expect(throws: GeoLocationError.self) {
                _ = try await service.lookup(ip: address, in: earlier)
            }
        }
        #expect(requests().isEmpty)
        // The newer trace is still served, before and after the late lookups.
        _ = try await service.lookup(ip: "8.8.8.8", in: newer)
        #expect(requests().count == 1)
    }

    /// Two traces overlap on one network; a change then ends both, and each is refused.
    @Test("a context no service made, or one from before a counted change, is looked up for nothing")
    func staleOrForeignContextIsRefused() async {
        let (session, requests) = Self.countingSession()
        let counter = JoinGeneration()
        let service = GeoLocationService(session: session, networks: { Self.home }, generation: counter)
        let first = await service.beginTrace()
        let second = await service.beginTrace()
        counter.advance()

        for trace in [first, second, GeoTraceContext()] {
            await #expect(throws: GeoLocationError.self) {
                _ = try await service.lookup(ip: "8.8.8.8", in: trace)
            }
        }
        #expect(requests().isEmpty)
    }

    /// The same with a caller that never announces its trace: the service was made on A,
    /// and by the first lookup the device has been to B and back. The networks read as
    /// they did when the service was made; only the change counter shows it.
    @Test("with no trace announced, a hop found on a network joined and left before the first lookup is not sent")
    func unannouncedTraceAcrossANetworkLeftIsNotSent() async {
        let (session, requests) = Self.countingSession()
        let counter = JoinGeneration()
        let service = GeoLocationService(session: session, networks: { Self.home }, generation: counter)

        counter.advance()
        counter.advance()

        for address in ["8.8.4.1", "8.8.8.8"] {
            await #expect(throws: GeoLocationError.self) {
                _ = try await service.lookup(ip: address)
            }
        }
        #expect(requests().isEmpty)
    }

    /// The trace starts on A; the device goes to B and comes back between two lookups, so
    /// the networks read the same both times. Only the change counter shows it, and a hop
    /// found in between could be B's.
    @Test("leaving and coming back between two lookups stops lookups, though the networks read the same")
    func awayAndBackIsAChange() async throws {
        let (session, requests) = Self.countingSession()
        let counter = JoinGeneration()
        let service = GeoLocationService(session: session, networks: { Self.home }, generation: counter)
        let trace = await service.beginTrace()
        _ = try await service.lookup(ip: "8.8.8.8", in: trace)

        counter.advance()
        counter.advance()

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: "8.8.4.1", in: trace)
        }
        #expect(requests().count == 1)
    }

    /// Each trace starts afresh: what is remembered is one network reading, not a history.
    @Test("the next trace is looked up from the network it starts on")
    func nextTraceStartsAfresh() async throws {
        let (session, requests) = Self.countingSession()
        let isOnB = Mutex(true)
        let counter = JoinGeneration()
        let service = GeoLocationService(
            session: session, networks: { isOnB.withLock { $0 } ? Self.publicLAN : Self.home }, generation: counter
        )
        let first = await service.beginTrace()
        isOnB.withLock { $0 = false }
        counter.advance()
        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: "8.8.8.8", in: first)
        }

        let second = await service.beginTrace()

        _ = try await service.lookup(ip: "8.8.8.8", in: second)
        _ = try await service.lookup(ip: "8.8.4.9", in: second)
        #expect(requests().count == 2)
    }

    /// A device that lists IPv6 networks and no IPv4 one, or the other way round: nothing
    /// shows an address of the missing family is outside its networks.
    @Test("with no network of an address's family listed, the address is not sent", arguments: [
        ("8.8.8.8", false), ("64:ff9b::808:808", false), ("2606:4700:4700::1111", true)
    ])
    func familyWithNothingListedSendsNothing(address: String, hasOnlyIPv4: Bool) async {
        let networks = Networks(records: [hasOnlyIPv4 ? NetworkFixtures.wifi : NetworkFixtures.wifi6])
        let (service, requests) = Self.service(on: networks)

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: address)
        }
        #expect(requests().isEmpty)
    }

    /// An IPv4 netmask with a gap says nothing of the interface's network.
    @Test("with an interface whose IPv4 netmask has a gap, no IPv4 address is sent", arguments: ["8.8.4.9", "8.8.8.8", "1.1.1.1"])
    func gappedIPv4NetmaskSendsNothing(address: String) async {
        let gapped = NetworkFixtures.Record(family: AF_INET, address: NetworkFixtures.ipv4("8.8.4.20"), netmask: [255, 0, 255, 0])
        let (service, requests) = Self.service(on: Networks(records: [NetworkFixtures.wifi, gapped]))

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: address)
        }
        #expect(requests().isEmpty)
    }

    /// A moment with no network listed doesn't switch lookups off for good.
    @Test("a reading with no network listed stops lookups only until the next trace")
    func unknownReadingDoesNotStick() async throws {
        let isOnline = Mutex(false)
        let session = MockURLProtocol.makeSession { request in
            let body = #"{"status":"success","country":"Testland","countryCode":"TL","region":"T","city":"Test","lat":1,"lon":2}"#
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200, httpVersion: nil, headerFields: nil)
            return (response ?? HTTPURLResponse(), Data(body.utf8))
        }
        let service = GeoLocationService(session: session, networks: { isOnline.withLock { $0 } ? Self.home : Networks(ipv4: []) })
        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: "8.8.8.8")
        }

        isOnline.withLock { $0 = true }
        let trace = await service.beginTrace()

        #expect(try await service.lookup(ip: "8.8.8.8", in: trace).country == "Testland")
    }

    /// This host's own networks, read for real: its addresses are local, a far one is not.
    @Test("this device's own addresses may be local; a distant one is not")
    func currentNetworksHoldThisDevice() {
        let networks = Networks.current()

        #expect(networks.ipv4.allSatisfy { networks.mayHold(NetworkUtilities.uint32ToIPv4($0.address)) })
        // Only a list that was read in full shows that an address is outside it.
        if !networks.ipv4.isEmpty, !networks.isIPv4Incomplete {
            #expect(!networks.mayHold("192.0.2.1"))
        }
    }
}
