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
#endif
