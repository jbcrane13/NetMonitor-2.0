#if DEBUG
import Foundation
import NetMonitorCore

/// The gateway service UI tests get with `UITEST_NO_GATEWAY=1` (#722): it never finds a gateway,
/// so the dashboard's first refresh ends with none and the Home badge says NO GATEWAY. The
/// simulator is on the host's network, where the real service always finds one.
@MainActor
final class UITestNoGatewayService: GatewayServiceProtocol {
    static var ifRequested: UITestNoGatewayService? {
        guard UITestBootstrap.isUITesting, ProcessInfo.processInfo.environment["UITEST_NO_GATEWAY"] == "1" else { return nil }
        return UITestNoGatewayService()
    }

    let gateway: GatewayInfo? = nil
    let detection: GatewayDetection? = .unavailable(guess: nil)
    let isLoading = false
    let latencyHistory: [Double] = []

    func detectGateway() async {}
}
#endif
