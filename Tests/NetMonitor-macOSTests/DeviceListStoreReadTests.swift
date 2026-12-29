import Foundation
import NetMonitorCore
import SwiftData
import Testing
@preconcurrency import UserNotifications
@testable import NetMonitor_macOS

/// A scan doesn't silence the rules that name a device while the store can't be read (#1004).
@Suite("The device list while the store can't be read (#1004)", .serialized)
@MainActor
struct DeviceListStoreReadTests {
    @Test func aRuleNamingADeviceStillFiresThroughAScansSteps() throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.rules.add(AlertRule(name: "NAS offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: rig.deviceID)))
        rig.rules.link(target: rig.target, to: rig.deviceID)
        #expect(rig.alertsForADownTarget() == ["NAS offline"], "the rule must post while the store reads, or the test proves nothing")

        try rig.breakStore()

        rig.coordinator.mergeSparseSnapshot([], profileID: nil)
        #expect(rig.listed == [rig.deviceID], "after the sparse merge")
        #expect(rig.alertsForADownTarget() == ["NAS offline"], "after the sparse merge")

        let answered = LocalDiscoveredDevice(ipAddress: "192.0.2.40", macAddress: "02:00:00:00:00:40", hostname: "example-nas")
        #expect(!rig.coordinator.reconcileScan([answered], profileID: nil), "the reconcile must fail")
        #expect(rig.listed == [rig.deviceID], "after a reconcile that failed")
        #expect(rig.alertsForADownTarget() == ["NAS offline"], "after a reconcile that failed")

        #expect(!rig.coordinator.reconcileScan([LocalDiscoveredDevice](), profileID: nil), "a scan in which nothing answered is not applied")
        #expect(rig.listed == [rig.deviceID], "after a scan in which nothing answered")
        #expect(rig.alertsForADownTarget() == ["NAS offline"], "after a scan in which nothing answered")
    }

    @Test func anotherNetworkShowsNoneOfTheLastNetworksRows() throws {
        let rig = try Rig()
        defer { rig.close() }
        #expect(rig.listed == [rig.deviceID])

        try rig.breakStore()
        rig.coordinator.mergeSparseSnapshot([], profileID: UUID())

        #expect(rig.listed.isEmpty)
    }

    /// Once a scan is saved, the rows read before it are stale: writing to one after a failed
    /// reload ends the app.
    @Test func aReloadThatFailsAfterASavedScanWritesNothing() throws {
        let rig = try Rig()
        defer { rig.close() }
        let silent = try rig.addSilentDevice(named: "example-printer")
        #expect(rig.listed.count == 2)
        var delivered = false
        rig.dispatcher.onDeliver = {
            delivered = true
            #expect(throws: Never.self) { try rig.breakStore() }
        }

        let answered = LocalDiscoveredDevice(ipAddress: "192.0.2.40", macAddress: "02:00:00:00:00:40", hostname: "example-nas")
        #expect(rig.coordinator.reconcileScan([answered], profileID: nil), "the scan was saved")

        #expect(delivered, "the store was never broken, so the test proves nothing")
        #expect(rig.listed.isEmpty)
        try rig.restoreStore()
        #expect(try rig.savedType(of: silent) == .unknown)
    }
}

// MARK: - Fixtures

private final class Poster: NotificationRequestPosting {
    private(set) var requests: [UNNotificationRequest] = []
    func post(_ request: UNNotificationRequest) { requests.append(request) }
}

/// Calls the test when a reconcile has saved its scan, before the coordinator reloads.
@MainActor
private final class Dispatcher: DeviceEventDispatcherProtocol {
    var onDeliver: () -> Void = {}
    func subscribe(_ handler: @escaping DeviceEventDispatcher.Handler) -> UUID { UUID() }
    func subscribe(owner: AnyObject, _ handler: @escaping DeviceEventDispatcher.Handler) -> UUID { UUID() }
    func unsubscribe(_ token: UUID) {}
    func deliver(_ batch: DeviceEventBatch) { onDeliver() }
}

/// A coordinator on a store in a file, holding one saved device, which the test can make unreadable.
@MainActor
private final class Rig {
    let coordinator: DeviceDiscoveryCoordinator
    let rules: AlertRuleStore
    let dispatcher = Dispatcher()
    let target = UUID()
    let deviceID: UUID
    private let container: ModelContainer
    private let suite = "DeviceListStoreRead.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let folder: URL
    private var files: UnreadableStore

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        folder = FileManager.default.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "rig.store")
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self, LocalDevice.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
        let device = LocalDevice(
            ipAddress: "192.0.2.40", macAddress: "02:00:00:00:00:40", hostname: "example-nas", deviceType: .storage
        )
        deviceID = device.id
        container.mainContext.insert(device)
        try container.mainContext.save()
        files = UnreadableStore(at: url)
        rules = AlertRuleStore(defaults: defaults)
        coordinator = DeviceDiscoveryCoordinator(
            modelContext: container.mainContext,
            bonjourScanner: BonjourDiscoveryService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            scanHistory: .forTesting(),
            dispatcher: dispatcher,
            joinClock: .forTests
        )
    }

    var listed: [UUID] { coordinator.discoveredDevices.map(\.id) }

    /// What a target going down posts, asked of new rules each time: a rule posts once an outage.
    func alertsForADownTarget() -> [String] {
        let poster = Poster()
        let alerts = MacRuleAlerts(
            store: rules, service: NotificationService(poster: poster, defaults: defaults), defaults: defaults,
            currentDevices: { [coordinator] in (coordinator.discoveredDevices, nil) },
            presence: { PresenceSnapshot(lastScans: [nil: Date()], now: Date()) }
        )
        alerts.activeTargets = { [target] in [target] }
        alerts.handle(targetResult: TargetCheckOutcome(
            targetID: target, name: "NAS", host: "192.0.2.40", isReachable: false, latency: nil, wentDown: true, cameUp: false
        ))
        return poster.requests.map(\.content.title)
    }

    /// A saved device with no type, whose name gives one, loaded into the list.
    func addSilentDevice(named name: String) throws -> UUID {
        let device = LocalDevice(ipAddress: "192.0.2.41", macAddress: "02:00:00:00:00:41", hostname: name)
        container.mainContext.insert(device)
        try container.mainContext.save()
        coordinator.mergeSparseSnapshot([], profileID: nil)
        return device.id
    }

    func savedType(of id: UUID) throws -> DeviceType {
        let rows = try ModelContext(container).fetch(FetchDescriptor<LocalDevice>())
        return try #require(rows.first { $0.id == id }).deviceType
    }

    func restoreStore() throws {
        try files.restore()
    }

    func breakStore() throws {
        try files.damage()
        #expect(throws: (any Error).self, "the store must not read, or the test proves nothing") {
            try container.mainContext.fetch(FetchDescriptor<LocalDevice>())
        }
    }

    func close() {
        try? files.restore()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
}
