import Testing
import Foundation
import NetMonitorCore
@testable import NetMonitor_macOS

// MARK: - #549: device detail probes the quick scan's ports

@Suite("Device detail port probe (#549)")
struct DeviceDetailPortProbeTests {
    /// A device opened before any scan is probed on exactly the ports a scan probes, so the two can't
    /// drift: telnet (23), a security-rule port the old detail list lacked, is among them and found.
    @Test func detailProbesTheQuickScanPortsAndKeepsTheOpenOnes() async {
        let scanner = RecordingPortScanner(open: [23, 80])

        let found = await ProDeviceDetailView.probeOpenPorts(on: "192.0.2.30", using: scanner)

        #expect(scanner.requested == [QuickPortScanPhase.commonPorts])
        #expect(scanner.requested.first?.contains(23) == true)
        #expect(found == [23, 80])
    }
}

/// Answers every requested port, open when listed; records the ports each scan asked for.
private final class RecordingPortScanner: PortScannerServiceProtocol, @unchecked Sendable {
    private let open: Set<Int>
    private(set) var requested: [[Int]] = []

    init(open: Set<Int>) {
        self.open = open
    }

    func scan(host: String, ports: [Int], timeout: TimeInterval) async -> AsyncStream<PortScanResult> {
        requested.append(ports)
        let open = open
        return AsyncStream { continuation in
            for port in ports {
                continuation.yield(PortScanResult(port: port, state: open.contains(port) ? .open : .closed))
            }
            continuation.finish()
        }
    }

    func stop() async {}
}
