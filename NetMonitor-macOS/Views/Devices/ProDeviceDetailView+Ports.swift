import NetMonitorCore

// MARK: - Port enrichment (#549)

extension ProDeviceDetailView {
    /// The open ports among the quick scan's (`QuickPortScanPhase.commonPorts`, #549), so a device
    /// opened before any scan is probed on the same ports a scan would probe.
    nonisolated static func probeOpenPorts(
        on ip: String, using scanner: any PortScannerServiceProtocol = PortScannerService()
    ) async -> [Int] {
        var open: [Int] = []
        for await result in await scanner.scan(host: ip, ports: QuickPortScanPhase.commonPorts, timeout: 1.5) where result.state == .open {
            open.append(result.port)
        }
        return open.sorted()
    }
}
