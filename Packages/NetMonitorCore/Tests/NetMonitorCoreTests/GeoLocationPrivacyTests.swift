import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore

/// A traced hop on this device's own network is shown, but its address is never sent to the
/// geolocation provider (#726). Every request goes to a per-session stub.
@Suite("geolocation sends only public addresses (#726)")
struct GeoLocationPrivacyTests {

    /// A geolocation service whose session counts what it is asked.
    private static func service() -> (service: GeoLocationService, requests: @Sendable () -> [String]) {
        let urls = Mutex<[String]>([])
        let session = MockURLProtocol.makeSession { request in
            urls.withLock { $0.append(request.url?.absoluteString ?? "") }
            let body = #"{"status":"success","country":"Testland","countryCode":"TL","region":"T","city":"Test","lat":1,"lon":2}"#
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200, httpVersion: nil, headerFields: nil)
            return (response ?? HTTPURLResponse(), Data(body.utf8))
        }
        return (GeoLocationService(session: session), { urls.withLock { $0 } })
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

        await #expect(throws: GeoLocationError.self) {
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
}
