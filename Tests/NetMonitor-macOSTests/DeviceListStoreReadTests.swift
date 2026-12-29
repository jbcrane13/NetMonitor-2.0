import Foundation
import NetMonitorCore
import SwiftData
import Testing
@preconcurrency import UserNotifications
@testable import NetMonitor_macOS

/// While the store can't be read, a scan doesn't silence the rules that name a device, and nothing but
/// the rules sees the rows read before (#1004): the real session, dispatcher and coordinator.
@Suite("The device list while the store can't be read (#1004)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct DeviceListStoreReadTests {
    @Test func aRuleNamingADeviceStillFiresThroughAScansSteps() async throws {
        try await withRig { rig in
            let nas = try rig.addDevice(at: "192.0.2.40", "example-nas")
            rig.addRules(naming: nas)
            let target = try rig.addTarget(at: "192.0.2.40", linkedTo: nas)
            rig.session.startMonitoring()
            #expect(try await rig.outage(of: target) == ["Any back", "Any down", "NAS back", "NAS down"], "while the store reads")

            try rig.breakStore()

            rig.coordinator.mergeSparseSnapshot([], profileID: nil)
            #expect(try await rig.outage(of: target) == ["Any back", "Any down", "NAS back", "NAS down"], "after the sparse merge")

            let answered = LocalDiscoveredDevice(ipAddress: "192.0.2.40", macAddress: "02:00:00:00:00:40", hostname: "example-nas")
            #expect(!rig.coordinator.reconcileScan([answered], profileID: nil), "the reconcile must fail")
            #expect(try await rig.outage(of: target) == ["Any back", "Any down", "NAS back", "NAS down"], "after a reconcile that failed")

            #expect(!rig.coordinator.reconcileScan([LocalDiscoveredDevice](), profileID: nil), "nothing answered: not applied")
            #expect(try await rig.outage(of: target) == ["Any back", "Any down", "NAS back", "NAS down"], "after a scan nothing answered")
        }
    }

    /// The rows read before are for the rules only: no view, scan or paired iPhone gets them.
    @Test func aFailedReadLeavesTheDeviceListEmpty() async throws {
        try await withRig { rig in
            _ = try rig.addDevice(at: "192.0.2.40", "example-nas")
            #expect(rig.sentToThePhone == ["192.0.2.40"])

            try rig.breakStore()
            rig.coordinator.mergeSparseSnapshot([], profileID: nil)

            #expect(rig.coordinator.discoveredDevices.isEmpty)
            #expect(rig.sentToThePhone.isEmpty)
        }
    }

    @Test func anotherNetworksRowsMatchNoRule() async throws {
        try await withRig { rig in
            let nas = try rig.addDevice(at: "192.0.2.40", "example-nas")
            rig.addRules(naming: nas)
            let target = try rig.addTarget(at: "192.0.2.40", linkedTo: nas)
            rig.session.startMonitoring()

            try rig.breakStore()
            rig.coordinator.mergeSparseSnapshot([], profileID: UUID())
            #expect(try await rig.outage(of: target) == ["Any back", "Any down"])

            rig.coordinator.mergeSparseSnapshot([], profileID: nil)
            #expect(try await rig.outage(of: target) == ["Any back", "Any down"])
        }
    }

    /// Once a scan is saved, the rows read before it are stale: another device may have the address now.
    @Test func aReloadThatFailsAfterASavedScanKeepsNoRows() async throws {
        try await withRig { rig in
            let nas = try rig.addDevice(at: "192.0.2.40", "example-nas")
            let silent = try rig.addDevice(at: "192.0.2.41", "example-printer")
            rig.addRules(naming: nas)
            let target = try rig.addTarget(at: "192.0.2.40", linkedTo: nas)
            rig.session.startMonitoring()
            var delivered = false
            rig.scans.onDeliver = {
                delivered = true
                #expect(throws: Never.self) { try rig.breakStore() }
            }

            let answered = LocalDiscoveredDevice(ipAddress: "192.0.2.40", macAddress: "02:00:00:00:00:40", hostname: "example-nas")
            #expect(rig.coordinator.reconcileScan([answered], profileID: nil), "the scan was saved")

            #expect(delivered, "the store was never broken, so the test proves nothing")
            #expect(rig.coordinator.discoveredDevices.isEmpty)
            #expect(try await rig.outage(of: target) == ["Any back", "Any down"])
            try rig.restoreStore()
            #expect(try rig.saved(silent)?.deviceType == .unknown)
        }
    }

    /// The device's address changed, or another context deleted it, and the store broke before its
    /// target was checked. The check is recorded and alerted, not as the device's, and the target stays.
    @Test(arguments: [false, true])
    func aTargetWhoseDeviceIsNotAtItsAddressIsStillChecked(deleted: Bool) async throws {
        try await withRig { rig in
            let nas = try rig.addDevice(at: "192.0.2.40", "example-nas")
            rig.addRules(naming: nas)
            let target = try rig.addTarget(at: "192.0.2.39", linkedTo: nas)
            rig.session.startMonitoring()
            try await rig.waitForCheck(of: target)
            if deleted {
                try rig.deleteElsewhere(nas)
            }

            try rig.breakStore()
            rig.coordinator.mergeSparseSnapshot([], profileID: nil)
            if deleted {
                try rig.restoreStore()
            }

            #expect(try await rig.outage(of: target) == ["Any back", "Any down"])
            #expect(target.host == "192.0.2.39")
        }
    }

    /// The scan before had the device offline and another device at its address: what answers is the
    /// other one, so only the rules for any target hear of it.
    @Test func anAddressAnotherDeviceTookKeepsTheOtherRules() async throws {
        try await withRig { rig in
            let nas = try rig.addDevice(at: "192.0.2.40", "example-nas", status: .offline)
            rig.addRules(naming: nas)
            rig.rules.add(AlertRule(name: "Any slow", trigger: .latencyAbove(milliseconds: 5)))
            let taker = LocalDiscoveredDevice(ipAddress: "192.0.2.40", macAddress: "02:00:00:00:00:77", hostname: "example-tv")
            #expect(rig.coordinator.reconcileScan([taker], profileID: nil))
            #expect(rig.coordinator.discoveredDevices.map(\.ipAddress) == ["192.0.2.40", "192.0.2.40"])
            let target = try rig.addTarget(at: "192.0.2.40", linkedTo: nas)
            rig.session.startMonitoring()
            try await rig.waitForCheck(of: target)

            try rig.breakStore()
            rig.coordinator.mergeSparseSnapshot([], profileID: nil)

            #expect(try await rig.outage(of: target) == ["Any back", "Any down", "Any slow"])
        }
    }

    /// A rule for any target alerts for each of a device's targets, as with no rows at all, though the
    /// device's outage is one, or its other interface was online.
    @Test(arguments: [false, true])
    func theRulesForAnyTargetLoseNothing(otherInterfaceOnline: Bool) async throws {
        try await withRig { rig in
            let nas = try rig.addDevice(at: "192.0.2.40", "example-nas")
            if otherInterfaceOnline {
                let wifi = try rig.addDevice(at: "192.0.2.42", "example-nas-wifi")
                try DeviceGroupWriter(context: rig.context).group([nas, wifi], primary: nas, source: .user)
            }
            rig.addRules(naming: nas)
            let web = try rig.addTarget(at: "192.0.2.40", linkedTo: nas)
            let files = try rig.addTarget(at: "192.0.2.40", linkedTo: nas)
            rig.session.startMonitoring()
            rig.coordinator.mergeSparseSnapshot([], profileID: nil)
            try rig.breakStore()
            rig.coordinator.mergeSparseSnapshot([], profileID: nil)

            try await rig.answer(web, up: false)
            try await rig.answer(files, up: false)

            #expect(rig.ruleAlerts == (otherInterfaceOnline ? ["Any down", "Any down"] : ["Any down", "Any down", "NAS down"]))
        }
    }
}

// MARK: - Rig

/// Runs `body` on a fresh rig and closes it, also when the body throws.
@MainActor
private func withRig(_ body: @MainActor (Rig) async throws -> Void) async throws {
    let rig = try Rig()
    do {
        try await body(rig)
    } catch {
        await rig.close()
        throw error
    }
    await rig.close()
}

@MainActor
private final class Poster: NotificationRequestPosting {
    var requests: [UNNotificationRequest] = []
    func post(_ request: UNNotificationRequest) { requests.append(request) }
}

/// Calls the test when a reconcile has saved its scan, before the coordinator reloads.
@MainActor
private final class ScanEvents: DeviceEventDispatcherProtocol {
    var onDeliver: () -> Void = {}
    func subscribe(_ handler: @escaping DeviceEventDispatcher.Handler) -> UUID { UUID() }
    func subscribe(owner: AnyObject, _ handler: @escaping DeviceEventDispatcher.Handler) -> UUID { UUID() }
    func unsubscribe(_ token: UUID) {}
    func deliver(_ batch: DeviceEventBatch) { onDeliver() }
}

/// The app's session, alerts and coordinator on a store in a file, which the test can make unreadable.
@MainActor
private final class Rig {
    private(set) var session: MonitoringSession!
    private(set) var coordinator: DeviceDiscoveryCoordinator!
    private var alerts: MacAlertDispatcher!
    let rules: AlertRuleStore
    let scans = ScanEvents()
    private let poster = Poster()
    private let checks = HeldChecks()
    private let suite = "DeviceListStoreRead.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let folder: URL
    private var files: UnreadableStore
    private var container: ModelContainer!
    var context: ModelContext { container.mainContext }

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        folder = FileManager.default.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "rig.store")
        files = UnreadableStore(at: url)
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self, LocalDevice.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
        rules = AlertRuleStore(defaults: defaults)
        session = MonitoringSession(
            modelContext: container.mainContext, anyHTTPService: checks, anyICMPService: checks, anyTCPService: checks, defaults: defaults
        )
        coordinator = DeviceDiscoveryCoordinator(
            modelContext: container.mainContext, bonjourScanner: BonjourDiscoveryService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            scanHistory: .forTesting(), dispatcher: scans, joinClock: .forTests
        )
        alerts = MacAlertDispatcher(service: NotificationService(poster: poster, defaults: defaults), store: rules, defaults: defaults)
        alerts.attach(to: session, discovery: coordinator)
    }

    /// The rules' notifications, by name.
    var ruleAlerts: [String] {
        poster.requests.filter { $0.content.categoryIdentifier == NotificationService.ruleMatchCategory }.map(\.content.title).sorted()
    }

    /// The addresses in the device list a paired iPhone gets.
    var sentToThePhone: [String] {
        let handler = CompanionMessageHandler(
            modelContext: context, monitoringSession: session, deviceDiscovery: coordinator, wakeOnLanService: WakeOnLANService(),
            icmpService: ICMPMonitorService(), networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            insightService: UnavailableInsightService()
        )
        guard case let .deviceList(list) = handler.generateDeviceList() else { return [] }
        return list.devices.map(\.ipAddress)
    }

    func addRules(naming device: UUID) {
        rules.add(AlertRule(name: "Any down", trigger: .wentOffline))
        rules.add(AlertRule(name: "Any back", trigger: .cameOnline))
        rules.add(AlertRule(name: "NAS down", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device)))
        rules.add(AlertRule(name: "NAS back", trigger: .cameOnline, conditions: AlertRuleConditions(deviceID: device)))
    }

    /// A saved device, loaded into the list.
    func addDevice(at address: String, _ name: String, status: DeviceStatus = .online) throws -> UUID {
        let mac = "02:00:00:00:00:\(address.suffix(2))"
        let device = LocalDevice(ipAddress: address, macAddress: mac, hostname: name, status: status)
        context.insert(device)
        try context.save()
        coordinator.mergeSparseSnapshot([], profileID: nil)
        return device.id
    }

    func saved(_ id: UUID) throws -> LocalDevice? {
        try ModelContext(container).fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == id })).first
    }

    func deleteElsewhere(_ id: UUID) throws {
        let other = ModelContext(container)
        try other.delete(model: LocalDevice.self, where: #Predicate { $0.id == id })
        try other.save()
        #expect(try saved(id) == nil)
    }

    func addTarget(at host: String, linkedTo device: UUID) throws -> NetworkTarget {
        let target = NetworkTarget(name: "NAS", host: host, targetProtocol: .icmp, checkInterval: 0.05)
        context.insert(target)
        try context.save()
        rules.link(target: target.id, to: device)
        return target
    }

    /// Has the target's checks fail, then answer again: the rules' alerts for that.
    func outage(of target: NetworkTarget) async throws -> [String] {
        poster.requests = []
        try await answer(target, up: false)
        try await answer(target, up: true)
        return ruleAlerts
    }

    /// Answers the target's held check, and returns once the result is recorded: the next check is held.
    func answer(_ target: NetworkTarget, up: Bool) async throws {
        try await waitForCheck(of: target)
        await checks.answer(target.id, up: up)
        try await waitForCheck(of: target)
        #expect(session.latestResults[target.id]?.isReachable == up, "the check was dropped")
    }

    func waitForCheck(of target: NetworkTarget) async throws {
        let id = target.id
        let deadline = ContinuousClock.now + .seconds(30)
        while await !checks.isHolding(id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await checks.isHolding(id), "no check is under way")
    }

    func breakStore() throws {
        try files.damage()
        #expect(throws: (any Error).self, "the store must not read, or the test proves nothing") {
            try context.fetch(FetchDescriptor<LocalDevice>())
        }
    }

    func restoreStore() throws {
        try files.restore()
    }

    /// Stops monitoring, then releases everything that holds the store before removing its folder.
    /// A check task holds the session while it runs, so the session going away means they have all ended.
    func close() async {
        try? restoreStore()
        session.stopMonitoring()
        await checks.releaseAll()
        scans.onDeliver = {}
        weak var running = session
        weak var held: ModelContainer? = container
        (session, alerts, coordinator, container) = (nil, nil, nil, nil)
        let deadline = ContinuousClock.now + .seconds(30)
        while running != nil || held != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(running == nil, "a check task is still running")
        defaults.removePersistentDomain(forName: suite)
        // Deleting an open store is an API violation to SQLite: one still held stays for the system to clear.
        if held == nil {
            try? FileManager.default.removeItem(at: folder)
        }
    }
}

/// Every check waits for the test's answer.
private actor HeldChecks: NetMonitor_macOS.NetworkMonitorService {
    private var waiting: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var isClosed = false

    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        // A check that arrives after the rig closed isn't held: nothing would answer it.
        let up = isClosed ? true : await withCheckedContinuation { waiting[request.id] = $0 }
        return MeasurementResult(targetID: request.id, timestamp: Date(), latency: up ? 10 : nil, isReachable: up, errorMessage: nil)
    }

    func isHolding(_ id: UUID) -> Bool {
        waiting[id] != nil
    }

    func answer(_ id: UUID, up: Bool) {
        waiting.removeValue(forKey: id)?.resume(returning: up)
    }

    func releaseAll() {
        isClosed = true
        for continuation in waiting.values {
            continuation.resume(returning: true)
        }
        waiting = [:]
    }
}
