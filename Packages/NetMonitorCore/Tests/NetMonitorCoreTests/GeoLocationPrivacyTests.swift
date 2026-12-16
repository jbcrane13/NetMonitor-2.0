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
    private static let home = Networks(ipv4: [LinkFixtures.wifi])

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
        return (GeoLocationService(session: session, mayBeLocal: networks.mayHold), { urls.withLock { $0 } })
    }

    @Test("an address that isn't on the public internet is not sent to the provider", arguments: [
        "127.0.0.1", "10.0.0.1", "172.16.5.1", "172.31.255.254", "192.168.1.1", "169.254.10.20", "100.64.0.9", "100.127.255.254",
        "0.0.0.0", "192.0.0.8", "192.0.0.1", "192.0.0.171", "192.88.99.2", "192.0.2.1",
        "198.18.0.1", "198.51.100.7", "203.0.113.9", "224.0.0.251", "240.0.0.1", "255.255.255.255",
        "::1", "::", "fe80::1", "fe80::1%en0", "fd12:3456:789a::1", "ff02::fb", "2001:db8::1",
        "2001::1", "2001:2::1", "2001:10::1", "2002:c0a8:101::1", "3fff::1", "5f00::1", "100::1", "64:ff9b:1::1",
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
        "2606:4700:4700::1111", "64:ff9b::808:808", "2001:1::1", "2001:3::1", "2001:4:112::1", "2001:20::1", "2001:30::1", "2620:4f:8000::1"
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
        let service = GeoLocationService(session: session, mayBeLocal: { _ in local.withLock { $0 } })
        _ = try await service.lookup(ip: "8.8.4.9")

        local.withLock { $0 = true }

        await #expect(throws: GeoLocationError.self) {
            _ = try await service.lookup(ip: "8.8.4.9")
        }
        #expect(requests.withLock { $0 } == 1)
    }

    /// This host's own networks, read for real: its addresses are local, a far one is not.
    @Test("this device's own addresses may be local; a distant one is not")
    func currentNetworksHoldThisDevice() {
        let networks = Networks.current()

        #expect(networks.ipv4.allSatisfy { networks.mayHold(NetworkUtilities.uint32ToIPv4($0.address)) })
        if !networks.ipv4.isEmpty {
            #expect(!networks.mayHold("192.0.2.1"))
        }
    }
}
