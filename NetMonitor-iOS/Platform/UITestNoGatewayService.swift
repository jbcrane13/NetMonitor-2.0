#if DEBUG
import Foundation
import NetMonitorCore

/// The gateway service UI tests get with `UITEST_NO_GATEWAY=1` (#722): a router that answers
/// one detection in four and is silent for the three after it, so the Home badge says
/// NO GATEWAY once the test has pulled to refresh from an answer into the silence. The
/// simulator is on the host's network, where the real router keeps answering.
///
/// A cycle, not a fixed count: the launch refresh can be dropped by the path monitor's first
/// report, and a later path update forgets an answer, so no one detection can be relied on to
/// be the answer the badge remembers. The next cycle supplies another.
@MainActor
@Observable
final class UITestNoGatewayService: GatewayServiceProtocol {
    static var ifRequested: UITestNoGatewayService? {
        guard UITestBootstrap.isUITesting, ProcessInfo.processInfo.environment["UITEST_NO_GATEWAY"] == "1" else { return nil }
        return UITestNoGatewayService()
    }

    private(set) var detection: GatewayDetection?
    let isLoading = false
    let latencyHistory: [Double] = []
    private var detections = 0

    var gateway: GatewayInfo? {
        detection?.routedGateway
    }

    func detectGateway() async {
        detections += 1
        detection = .routed(GatewayInfo(ipAddress: "192.168.1.1", latency: detections % 4 == 1 ? 2 : nil))
    }
}
#endif
