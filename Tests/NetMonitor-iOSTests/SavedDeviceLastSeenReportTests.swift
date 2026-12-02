import Foundation
import NetMonitorCore
import NetworkScanKit
import PDFKit
import SwiftData
import Testing
@testable import NetMonitor_iOS

/// #541: a scan refreshes a saved device's `lastSeen`, so the PDF report's "newest 35" devices are
/// the most recently seen, not the most recently saved. Fixed on main by #582/#589 (`fe9b9120`):
/// every iPhone scan is reconciled into the saved rows.
@Suite("Saved devices' last seen follows scans (#541)", .serialized)
@MainActor
final class SavedDeviceLastSeenReportTests {
    let home = UUID()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    nonisolated let suiteName = "SavedDeviceLastSeenReportTests.\(UUID().uuidString)"
    let container: ModelContainer

    init() throws {
        let schema = AppModelStore.schema
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
    }

    deinit {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    var defaults: UserDefaults {
        UserDefaults(suiteName: suiteName) ?? .standard
    }

    var history: ScanHistory {
        ScanHistory(defaults: defaults)
    }

    func rows() throws -> [LocalDevice] {
        try ModelContext(container).fetch(FetchDescriptor<LocalDevice>())
    }

    /// Saves the NAS first, then 35 more devices a minute apart: by save order, the NAS is the oldest.
    func saveDevices() throws {
        let context = ModelContext(container)
        let nas = LocalDevice(ipAddress: "192.168.1.5", macAddress: "AA:BB:CC:00:00:05", hostname: "old-nas", networkProfileID: home)
        nas.lastSeen = start
        context.insert(nas)
        for index in 1 ... 35 {
            let device = LocalDevice(
                ipAddress: "192.168.1.\(100 + index)", macAddress: "", customName: String(format: "dev-%02d", index), networkProfileID: home
            )
            device.lastSeen = start.addingTimeInterval(Double(index) * 60)
            context.insert(device)
        }
        try context.save()
    }

    /// The scan finds the NAS, as the app saves a scan.
    func scanFindingTheNAS(at date: Date) {
        let nas = DiscoveredDevice(
            ipAddress: "192.168.1.5", hostname: "old-nas", vendor: nil, macAddress: "AA:BB:CC:00:00:05", latency: 4, discoveredAt: date,
            source: .local, networkProfileID: home
        )
        let saved = BackgroundTaskService.reconcileAndPublish(
            [nas], scanDate: date, network: home, in: container, history: history, summaries: SavedDeviceSummaryModel(),
            defaults: defaults, reloadWidget: false, dispatcher: DeviceEventDispatcher(), now: date
        )
        #expect(saved)
    }

    @Test func aScanAdvancesTheMatchingSavedRowsLastSeen() throws {
        try saveDevices()
        let scanDate = start.addingTimeInterval(3600)
        scanFindingTheNAS(at: scanDate)

        let nas = try #require(try rows().first { $0.hostname == "old-nas" })
        #expect(nas.lastSeen == scanDate)
        #expect(nas.status == .online)
    }

    @Test func aReportOfMoreThan35DevicesIncludesTheOneTheLatestScanSaw() throws {
        try saveDevices()
        let scanDate = start.addingTimeInterval(3600)
        scanFindingTheNAS(at: scanDate)

        let data = try PDFReportGenerator.generateNetworkReport(
            devices: rows(), toolResults: [], speedTests: [], presence: history.presenceSnapshot(now: scanDate)
        )
        let report = data.flatMap { PDFDocument(data: $0)?.string } ?? ""

        #expect(report.contains("Discovered Devices (35 of 36)"))
        #expect(report.contains("old-nas"), "the device the latest scan saw is among the newest 35")
        #expect(!report.contains("dev-01"), "the least recently seen device is the one left out")
    }
}
