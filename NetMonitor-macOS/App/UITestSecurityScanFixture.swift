import Foundation
import NetworkScanKit

extension UITestScanFixture {
    /// Debug builds with `UITEST_SCAN_CAMERA` and `--seed-security-devices` (#548): the seeded camera
    /// (telnet 23 and HTTP 80 saved open) answers the fixture scan. `closed`: every quick-scan port
    /// answered, only 80 open and the rest refused. `unprobed`: no port gave an answer.
    static var securityCameraScan: [DiscoveredDevice] {
        #if DEBUG
        let mode = ProcessInfo.processInfo.environment["UITEST_SCAN_CAMERA"]
        guard mode == "closed" || mode == "unprobed", ProcessInfo.processInfo.arguments.contains("--seed-security-devices") else { return [] }
        return [DiscoveredDevice(
            ipAddress: "192.168.77.30", hostname: "uitest-camera", vendor: nil, macAddress: "02:00:00:77:00:30", latency: 3,
            discoveredAt: Date(), source: .local,
            openPorts: mode == "closed" ? [80] : nil, probedPorts: mode == "closed" ? QuickPortScanPhase.commonPorts : nil
        )]
        #else
        return []
        #endif
    }
}
