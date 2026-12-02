import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import Testing
@testable import NetMonitor_iOS

/// #515: after a relaunch, the first scan logs only the devices that really joined. The devices a
/// launch saved are in the store, and its scans in the scan history, so a new launch (a fresh
/// dispatcher, listener and reconciler, nothing in memory) diffs against them. Fixed on main by
/// #603/#619 (`2449ba46`), which made the Timeline's device entries the reconciler's events.
@Suite("Device events after a relaunch (#515)", .serialized)
@MainActor
final class RelaunchDeviceEventsTests {
    let home = UUID()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    nonisolated let suiteName = "RelaunchDeviceEventsTests.\(UUID().uuidString)"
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

    func seen(_ index: Int, name: String) -> DiscoveredDevice {
        DiscoveredDevice(
            ipAddress: "192.168.1.\(10 + index)", hostname: name, vendor: nil, macAddress: "AA:BB:CC:DD:EE:0\(index)", latency: 3,
            discoveredAt: start, source: .local, networkProfileID: home
        )
    }

    /// One app launch: its own dispatcher and Timeline listener, as `NetmonitorApp` makes them.
    @MainActor
    final class Launch {
        let dispatcher = DeviceEventDispatcher()
        let timeline = SpyNetworkEventService()
        let listener: EventListenerService

        init() {
            listener = EventListenerService(eventService: timeline, discoveryService: MockDeviceDiscoveryService(), dispatcher: dispatcher)
            listener.start()
        }

        var deviceEntries: [String] {
            timeline.loggedEvents.filter { [.deviceJoined, .deviceLeft].contains($0.type) }.map(\.title)
        }
    }

    /// A scan saved as the app saves one: a fresh reconciler on the app's container and the
    /// persisted scan history.
    func scan(_ devices: [DiscoveredDevice], at date: Date, in launch: Launch) {
        let saved = BackgroundTaskService.reconcileAndPublish(
            devices, scanDate: date, network: home, in: container, history: ScanHistory(defaults: defaults),
            summaries: SavedDeviceSummaryModel(), defaults: defaults, reloadWidget: false, dispatcher: launch.dispatcher, now: date
        )
        #expect(saved)
    }

    @Test func theFirstScanAfterARelaunchLogsOnlyTheDeviceThatJoined() {
        let saved = [seen(0, name: "router"), seen(1, name: "office-printer"), seen(2, name: "living-room-tv")]
        let first = Launch()
        scan(saved, at: start, in: first)
        #expect(first.deviceEntries.isEmpty, "the network's first scan is the baseline")

        let relaunch = Launch()
        scan(saved + [seen(3, name: "pixel-8")], at: start.addingTimeInterval(600), in: relaunch)

        #expect(relaunch.deviceEntries == ["Device Joined: pixel-8"], "the saved devices didn't join again")
    }
}
