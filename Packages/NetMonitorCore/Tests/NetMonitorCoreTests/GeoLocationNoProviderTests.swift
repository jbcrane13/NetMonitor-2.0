import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore

/// Geo Trace's location provider is gone (#1083): a hop, which used to be sent to it, is answered
/// "unavailable" and nothing leaves the app. That includes private hops, which this version sent too. No test here can reach the provider: every
/// request would go to a stub.
@Suite("Geo Trace asks no location provider (#1083)")
struct GeoLocationNoProviderTests {
    private static func isUnavailable(_ error: GeoLocationError?) -> Bool {
        guard case .unavailable? = error else { return false }
        return true
    }

    @Test("an address sends no request and reports that lookup is unavailable", arguments: [
        "8.8.8.8", "1.1.1.1", "172.15.0.1", "172.32.0.1", "100.63.0.1", "100.128.0.1", "192.167.1.1", "169.253.1.1", "223.255.255.1",
        "192.0.0.9", "192.0.0.10", "192.88.99.1", "192.31.196.1", "192.175.48.1",
        "2606:4700:4700::1111", "64:ff9b::808:808", "64:ff9b::c000:9", "2001:1::1", "2001:3::1", "2001:4:112::1", "2001:20::1", "2001:30::1",
        "2620:4f:8000::1", "192.168.1.1", "10.0.0.1", "100.64.0.9", "fe80::1", "router.local", ""
    ])
    func addressSendsNothing(address: String) async {
        let requests = Mutex<[String]>([])
        let session = MockURLProtocol.makeSession { request in
            requests.withLock { $0.append(request.url?.absoluteString ?? "") }
            throw URLError(.notConnectedToInternet)
        }
        let service = GeoLocationService(session: session)

        // Twice: an answer must not come from an earlier lookup either.
        for _ in 0 ..< 2 {
            let error = await #expect(throws: GeoLocationError.self) { try await service.lookup(ip: address) }
            #expect(Self.isUnavailable(error))
        }
        #expect(requests.withLock { $0 }.isEmpty)
    }

    /// The service as both apps make it, with no session passed in.
    @Test("the default service sends the old provider nothing")
    func defaultServiceSendsNothing() async throws {
        OldProviderTrap.requests.withLock { $0 = [] }
        try #require(URLProtocol.registerClass(OldProviderTrap.self))
        defer { URLProtocol.unregisterClass(OldProviderTrap.self) }

        // First the trap has to catch a request made the way the old service made them, or the test
        // stops here. Uncaught, this one ends at a closed port on this host.
        let control = try #require(URL(string: "http://127.0.0.1:9\(OldProviderTrap.controlPath)"))
        _ = try? await URLSession.shared.data(for: URLRequest(url: control, timeoutInterval: 5))
        try #require(OldProviderTrap.requests.withLock { $0 } == [control])

        let error = await #expect(throws: GeoLocationError.self) { try await GeoLocationService().lookup(ip: "8.8.8.8") }

        #expect(Self.isUnavailable(error))
        #expect(OldProviderTrap.requests.withLock { $0 } == [control])
    }
}

/// Refuses every request to the old provider before it leaves the process, and records it.
private final class OldProviderTrap: URLProtocol, @unchecked Sendable {
    static let controlPath = "/old-provider-trap"
    static let requests = Mutex<[URL]>([])

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host()?.hasSuffix("ip-api.com") == true || request.url?.path() == controlPath
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let url = request.url {
            Self.requests.withLock { $0.append(url) }
        }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
