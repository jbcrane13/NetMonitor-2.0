import Testing
import Foundation
import SwiftData
import NetworkScanKit
@testable import NetMonitorCore

/// #548: a port the scan probed and found closed leaves the row's `openPorts`; a port it didn't
/// probe, or a scan that probed nothing, keeps the last known state.
@Suite("ScanReconciler open ports (#548)", .serialized)
@MainActor
final class ScanReconcilerOpenPortsTests {
    let home = UUID()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    nonisolated let suiteName = "ScanReconcilerOpenPortsTests.\(UUID().uuidString)"

    deinit {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    func camera(open: [Int]?, probed: [Int]?) -> DiscoveredDevice {
        DiscoveredDevice(
            ipAddress: "192.168.7.23", hostname: "camera", vendor: nil, macAddress: "AA:BB:CC:00:00:23", latency: 5,
            discoveredAt: start, source: .local, networkProfileID: home, openPorts: open, probedPorts: probed
        )
    }

    /// Reconciles two scans of the camera and returns its saved ports after the second.
    func portsAfter(_ first: DiscoveredDevice, then second: DiscoveredDevice) throws -> [Int]? {
        let container = try ModelContainer(for: LocalDevice.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let reconciler = try ScanReconciler(context: context, history: ScanHistory(defaults: #require(UserDefaults(suiteName: suiteName))))
        try reconciler.reconcile([first], networkProfileID: home, scanDate: start, now: start)
        let later = start.addingTimeInterval(600)
        try reconciler.reconcile([second], networkProfileID: home, scanDate: later, now: later)
        return try context.fetch(FetchDescriptor<LocalDevice>()).first?.openPorts
    }

    @Test func aProbedClosedPortIsDroppedAndAnUnprobedOneKept() throws {
        let ports = try portsAfter(camera(open: [23, 80, 9000], probed: nil), then: camera(open: [80], probed: [22, 23, 80]))
        #expect(ports == [80, 9000])
    }

    @Test func aScanThatProbedNothingKeepsEveryPort() throws {
        let ports = try portsAfter(camera(open: [23, 80], probed: nil), then: camera(open: nil, probed: nil))
        #expect(ports == [23, 80])
    }

    @Test func everyProbedPortClosedLeavesNone() throws {
        let ports = try portsAfter(camera(open: [23], probed: nil), then: camera(open: [], probed: [23, 80]))
        #expect(ports?.isEmpty == true)
        let row = LocalDevice(ipAddress: "192.168.7.23", macAddress: "AA:BB:CC:00:00:23", deviceType: .camera, openPorts: ports)
        #expect(SecurityRuleTable.findings(for: [row]).isEmpty)
    }
}
