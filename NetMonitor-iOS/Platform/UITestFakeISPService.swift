import Foundation
import NetMonitorCore

#if DEBUG
/// A public IP stand-in for UI tests: the dashboard's WAN card shows a fixture address instead of
/// waiting on an outside lookup that can be slow or rate-limited.
///
/// Enabled only in Debug builds, under `--uitesting`, with `UITEST_FAKE_ISP=1`. The whole type is
/// compiled out of Release. The address is from a documentation range (RFC 5737), so it identifies
/// nobody.
@MainActor
@Observable
final class UITestFakeISPService: PublicIPServiceProtocol {
    static let isEnabled: Bool =
        UITestBootstrap.isUITesting && ProcessInfo.processInfo.environment["UITEST_FAKE_ISP"] == "1"

    static let publicIP = "203.0.113.7"

    private(set) var ispInfo: ISPInfo?
    private(set) var isLoading = false

    func fetchPublicIP(forceRefresh: Bool) async {
        ispInfo = ISPInfo(publicIP: Self.publicIP)
    }
}

/// Under `UITEST_NETWORK_MOVE=1`, the real public IP service with made-up answers, one per network (#1227).
/// This answers every request of the service's session, so none leaves the device.
final class UITestMovingIPProtocol: URLProtocol {
    @MainActor
    static func service() -> PublicIPService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        return PublicIPService(session: URLSession(configuration: configuration), changes: UITestNetworkMove.changes)
    }

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((UITestNetworkMove.hasMoved ? "198.51.100.1" : "203.0.113.1").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
