import Testing
import Foundation
import NetMonitorCore
@testable import NetMonitor_macOS

// MARK: - #826: a device that answers a ping is seen, even without a readable time

@Suite("Device detail latency (#826)")
@MainActor
struct DeviceDetailLatencyTests {
    private func offlineDevice() -> LocalDevice {
        let device = LocalDevice(ipAddress: "192.0.2.30", macAddress: "02:00:00:00:00:30")
        device.status = .offline
        device.lastSeen = .distantPast
        return device
    }

    @Test func answerWithoutReadableTimeStillMarksTheDeviceSeen() throws {
        let device = offlineDevice()
        let ping = try ShellPingOutputParser.parseResult("""
        5 packets transmitted, 5 packets received, 0.0% packet loss
        round-trip min/avg/max/stddev = ?/?/?/? ms
        """)

        ProDeviceDetailView.recordAnswer(ping, on: device)

        #expect(device.status == .online)
        #expect(device.lastSeen > .distantPast)
        #expect(device.lastLatency == nil)
        #expect(device.latencyHistory.isEmpty)
    }

    @Test func answerWithTimeRecordsIt() throws {
        let device = offlineDevice()
        let ping = try ShellPingOutputParser.parseResult("""
        5 packets transmitted, 5 packets received, 0.0% packet loss
        round-trip min/avg/max/stddev = 1.000/2.500/4.000/0.500 ms
        """)

        ProDeviceDetailView.recordAnswer(ping, on: device)

        #expect(device.status == .online)
        #expect(device.lastSeen > .distantPast)
        #expect(device.lastLatency == 2.5)
    }
}
