import Foundation
@testable import NetMonitorCore
import NetworkScanKit
import Observation
import SwiftData
import Testing
@testable import NetMonitor_iOS

/// How long a step may take before the test gives up: generous, so a loaded runner can't fail it.
private let waitLimit: Duration = .seconds(30)

/// The Timeline's "Scan Complete" is written for a scan that ran to the end, and for no other (#785).
/// The real discovery service, updater and listener, with a fixture scan that waits until the test lets it go.
@Suite(.serialized)
@MainActor
struct ScanTimelineTests {
    /// The replacement is held until the updater has seen the dropped scan run and then end.
    @Test func aScanDroppedByAPathChangeIsNotLogged() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.watch()

        let dropped = try await rig.start(finding: 3)
        await rig.untilTheUpdaterSees(scanning: true)
        rig.clock.generation.advance()
        await rig.finish(dropped)
        await rig.untilTheUpdaterSees(scanning: false)
        #expect(rig.entries.isEmpty, "the dropped scan isn't logged")
        #expect(rig.discovery.droppedScanCount == 1)

        try await rig.scan(finding: 2)
        try await rig.expectEntries([2])
    }

    /// The join cancels the scan while there is no local network to scan yet, so its replacement is held
    /// until the updater has seen the cancelled scan end.
    @Test func aScanCancelledByJoiningAnotherNetworkIsNotLogged() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.watch()

        let first = try await rig.start(finding: 3)
        await rig.untilTheUpdaterSees(scanning: true)
        rig.discovery.localInterfaces = { [] }
        let cancel = Task { await rig.discovery.rescanAfterNetworkChange(profile: nil) }
        // The clock isn't advanced, so only the cancel keeps the first scan from being published:
        // hold it until the cancel has reached it.
        await rig.waitForCancel(first.gate)
        await rig.finish(first)
        await cancel.value
        await rig.untilTheUpdaterSees(scanning: false)
        #expect(rig.entries.isEmpty, "the cancelled scan isn't logged")
        // Cancelled, not thrown away as stale.
        #expect(rig.discovery.droppedScanCount == 0)

        rig.counts.append(2)
        rig.discovery.localInterfaces = Rig.wiFi
        let join = Task { await rig.discovery.rescanAfterNetworkChange(profile: Rig.away) }
        try await rig.scanStarted(number: 2).release()
        await join.value
        try await rig.expectEntries([2])
    }

    @Test(arguments: [false, true])
    func aScanTakenBackIsNotLoggedAgain(afterAnEarlierScan: Bool) async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.watch()
        var logged: [Int] = []
        if afterAnEarlierScan {
            try await rig.scan(finding: 2)
            logged.append(2)
            try await rig.expectEntries(logged)
        }
        try await rig.scan(finding: 3)
        logged.append(3)
        try await rig.expectEntries(logged)

        let token = try #require(rig.discovery.completedScanToken)
        rig.clock.generation.advance()
        await rig.untilTheUpdaterLooks { #expect(rig.discovery.retractScan(token)) }

        try await rig.scan(finding: 4)
        try await rig.expectEntries(logged + [4])
    }

    /// The Map can scan a network added by hand while the phone is on `home`: its devices are saved under
    /// the scanned one. No UI test sees this, because the Dashboard lists only the phone's network (#1112).
    @Test func aScanOfAnAddedNetworkIsSavedUnderThatNetwork() async throws {
        let rig = try Rig()
        defer { rig.close() }
        let networks = NetworkProfileManager(userDefaults: rig.defaults, activeProfilesProvider: { [home = Rig.home] in [home] })
        let office = try #require(networks.addProfile(gateway: "192.168.60.1", subnet: "192.168.60.0/24", name: "Example Office"))
        rig.clock.networkIsCurrent = { networks.observationNetworkIsCurrent($0) } // the app's own rule
        try await rig.finish(rig.start(finding: 2, on: office))
        rig.updater.handleScanChange()
        #expect(try rig.savedNetworks() == [office.id, office.id])
    }

    @Test func aStoppedScanIsNotLogged() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.watch()

        let stopped = try await rig.start(finding: 3)
        await rig.untilTheUpdaterSees(scanning: true)
        await rig.untilTheUpdaterLooks { rig.discovery.stopScan() }
        await rig.finish(stopped)

        try await rig.scan(finding: 2)
        try await rig.expectEntries([2])
    }

    /// The next scan starts before the updater looks, and finishes: it replaces the first, which is
    /// never saved, so only the next one is logged.
    @available(iOS 26, *) // Task.immediate
    @Test func aScanReplacedBeforeAnyoneLookedIsNotLogged() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.watch()

        let next = try await rig.scan(finding: 3, thenAtOnce: 2)
        rig.updater.handleScanChange()
        #expect(rig.entries.isEmpty, "the updater waits for the running scan")
        await rig.finish(next)
        rig.updater.handleScanChange()

        #expect(try rig.savedRows() == 2, "only the next scan was saved")
        try await rig.expectEntries([2])
    }

    /// The next scan starts before the updater looks, and is stopped: the first is still the last
    /// finished scan, so it is saved, and logged with its own count.
    @available(iOS 26, *) // Task.immediate
    @Test func aFinishedScanIsLoggedWithItsOwnCountWhenTheNextIsStopped() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.watch()

        let next = try await rig.scan(finding: 3, thenAtOnce: 2)
        rig.updater.handleScanChange()
        #expect(rig.entries.isEmpty, "the updater waits for the running scan")
        rig.discovery.stopScan()
        await rig.finish(next)
        rig.updater.handleScanChange()

        #expect(try rig.savedRows() == 3, "the first scan was saved")
        try await rig.expectEntries([3])
    }

    @Test func aFinishedScanIsLoggedOnce() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.watch()

        try await rig.scan(finding: 3)

        try await rig.expectEntries([3])
    }

    @Test func aScanRunningAsTheListenerStartsIsLoggedOnce() async throws {
        let rig = try Rig()
        defer { rig.close() }

        let running = try await rig.start(finding: 3)
        rig.watch()
        await rig.finish(running)

        try await rig.expectEntries([3])
    }

    /// A scan from before the app was opened is saved, not logged. One that is the last scan again, as a
    /// later one is taken back, isn't logged twice.
    @Test func aScanTheUpdaterTakesAgainIsNotLogged() async throws {
        let rig = try Rig()
        defer { rig.close() }
        try await rig.scan(finding: 4)
        rig.watch()
        try await rig.scan(finding: 3)
        try await rig.expectEntries([3])
        try await rig.finish(rig.start(finding: 2, on: Rig.away))
        try await rig.expectEntries([3, 2])

        // Only the later scan's network stops being current, so the restored scan can be taken again.
        let token = try #require(rig.discovery.completedScanToken)
        rig.clock.networkIsCurrent = { $0 == Rig.home.id }
        await rig.untilTheUpdaterLooks { #expect(rig.discovery.retractScan(token)) }

        try await rig.scan(finding: 1)
        try await rig.expectEntries([3, 2, 1])
    }

    // MARK: - With the order of a path update, the save and the next scan forced

    /// The updater saves, then a path update arrives.
    @Test func aSavedScanIsLoggedThoughThePathThenChanges() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.watch()

        try await rig.scan(finding: 3) {
            rig.updater.handleScanChange()
            rig.clock.generation.advance()
        }
        #expect(try rig.savedRows() == 3, "the scan was saved")
        #expect(rig.discovery.droppedScanCount == 0)

        try await rig.expectEntries([3])
    }

    /// A path update arrives before the updater's own turn, which takes the scan back (#1009).
    @Test(arguments: [false, true])
    func aScanTakenBackBeforeItIsSavedIsNotLogged(afterAnEarlierScan: Bool) async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.watch()
        var logged: [Int] = []
        if afterAnEarlierScan {
            try await rig.scan(finding: 2)
            logged = [2]
            try await rig.expectEntries(logged)
        }

        try await rig.scan(finding: 3) { rig.clock.generation.advance() }
        await rig.untilDropped(1)
        #expect(rig.entries.count == logged.count, "nothing of the scan was kept")

        try await rig.scan(finding: 4)
        try await rig.expectEntries(logged + [4])
    }

    /// The first scan is saved, and the next one starts in the same turn (#1009).
    @available(iOS 26, *) // Task.immediate
    @Test func aSavedScanIsLoggedThoughTheNextStartsAtOnce() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.watch()

        let next = try await rig.scan(finding: 3, thenAtOnce: 2, saved: true)
        await rig.finish(next)

        try await rig.expectEntries([3, 2])
        #expect(try rig.savedRows() == 5, "both scans were saved")
    }

    /// The next scan starts before the updater looks, and the path changes as it runs or once it has
    /// finished: both scans are taken back, and the restored one isn't logged either (#1009).
    @available(iOS 26, *) // Task.immediate
    @Test(arguments: [false, true])
    func neitherScanIsLoggedWhenBothAreTakenBack(theNextFinishes: Bool) async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.watch()

        let next = try await rig.scan(finding: 3, thenAtOnce: 2)
        if theNextFinishes {
            rig.onScanEnd { rig.clock.generation.advance() }
        } else {
            rig.clock.generation.advance()
        }
        await rig.finish(next)
        await rig.untilDropped(theNextFinishes ? 1 : 2)
        await rig.updaterTurn()

        #expect(try rig.savedRows() == 0)
        #expect(rig.entries.isEmpty)
    }

    /// Saving fails: each finished scan is still logged at once, one that waits behind another too, and a
    /// retry or giving up adds no entry. The updater isn't started, as each of its looks is one more try.
    @Test(arguments: [false, true])
    func aScanThatIsntSavedYetIsLoggedOnce(savedLater: Bool) async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.savingFails = true

        try await rig.scan(finding: 3) { rig.updater.handleScanChange() }
        try await rig.expectEntries([3])
        try await rig.scan(finding: 2) { rig.updater.handleScanChange() }
        try await rig.expectEntries([3, 2])
        #expect(try rig.savedRows() == 0)

        rig.savingFails = !savedLater
        for _ in 0 ..< 2 * DeviceRecordUpdater.maxAttempts {
            rig.updater.handleScanChange()
        }
        #expect(try rig.savedRows() == (savedLater ? 3 : 0))
        try await rig.expectEntries([3, 2])
    }

    /// The finished scan's count, although the live list already shows another (the next scan's).
    @Test func theEntryCountsTheFinishedScansOwnDevices() throws {
        let rig = try Rig()
        defer { rig.close() }
        let discovery = MockMovedOnDiscovery()

        discovery.finishThree()
        rig.makeUpdater(discovery).handleScanChange()

        #expect(rig.entries == ["Scan Complete — 3 devices found"])
    }
}

// MARK: - Rig

@MainActor
private final class Rig {
    static let home = profile("en0", third: 50)
    static let away = profile("en1", third: 60)
    /// Not the test host's: without a local network a detected one isn't scanned (#919).
    static let wiFi: () -> [NetworkUtilities.InterfaceIPv4] = { [(name: "en0", address: "192.0.2.1")] }

    let clock = NetworkJoinClock.forTests
    let events = SpyNetworkEventService()
    /// What each scan finds, in order.
    var counts: [Int] = []
    private var gates: [ScanGate] = []
    private let suite = "scan-timeline-\(UUID())"
    let defaults: UserDefaults
    private let container: ModelContainer
    /// The updater saves in this container; kept, as SwiftData traps when a row outlives its store.
    private static var stores: [ModelContainer] = []

    var savingFails = false
    /// The saved-row updater. A test can also call it, where it wants it in the order.
    private(set) lazy var updater = makeUpdater(watched)

    func makeUpdater(_ discovery: any DeviceDiscoveryServiceProtocol) -> DeviceRecordUpdater {
        DeviceRecordUpdater(
            discoveryService: discovery,
            reconciler: ScanReconciler(context: container.mainContext, history: ScanHistory(defaults: defaults), save: { [weak self] in
                if self?.savingFails == true {
                    throw CocoaError(.fileWriteUnknown)
                }
                try $0.save()
            }),
            currentNetworkProfileID: { Rig.home.id }, joinClock: clock,
            onScanFinished: { [listener] in listener.logScan(finished: $0, devices: $1) } // as in `NetmonitorApp`
        )
    }

    /// Starts the listener and the updater, as the app does.
    func watch() {
        listener.start()
        updater.start()
    }

    private(set) lazy var discovery = DeviceDiscoveryService(
        userDefaults: defaults, joinClock: clock, postScanDeadline: .seconds(2), enrich: { _, _, _ in },
        pipelineFactory: { [weak self] _, _ in
            guard let self else { return ScanPipeline(steps: []) }
            let gate = ScanGate()
            let phase = HeldScanPhase(count: counts[gates.count], gate: gate)
            gates.append(gate)
            return ScanPipeline(steps: [.init(phases: [phase], concurrent: false)])
        }
    )
    private lazy var watched = MockWatchedDiscovery(discovery)
    private(set) lazy var listener = EventListenerService(eventService: events, discoveryService: watched, dispatcher: DeviceEventDispatcher())

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        let schema = Schema([LocalDevice.self, MonitoringTarget.self, ToolResult.self, SpeedTestResult.self, PairedMac.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        Self.stores.append(container)
        discovery.localInterfaces = Self.wiFi
    }

    func savedRows() throws -> Int {
        try container.mainContext.fetchCount(FetchDescriptor<LocalDevice>())
    }

    func savedNetworks() throws -> [UUID?] {
        try container.mainContext.fetch(FetchDescriptor<LocalDevice>()).map(\.networkProfileID)
    }

    /// Runs a scan, and `ended` in the very turn it ends: after it is published and `isScanning` is
    /// false, before the updater's own turn.
    func scan(finding count: Int, ended: @escaping @MainActor () -> Void) async throws {
        let running = try await start(finding: count)
        var ran = false
        onScanEnd {
            ran = true
            ended()
        }
        await finish(running)
        #expect(ran, "the forced step must have run")
    }

    /// Runs a scan, starts the next one in the very turn the first ends, before the updater's own
    /// turn, and returns once the updater has looked with the next one running.
    @available(iOS 26, *)
    func scan(finding count: Int, thenAtOnce nextCount: Int, saved: Bool = false) async throws -> (task: Task<Void, Never>, gate: ScanGate) {
        var next: Task<Void, Never>?
        var looks = 0
        try await scan(finding: count) { [self] in
            if saved {
                updater.handleScanChange()
            }
            looks = watched.looks
            counts.append(nextCount)
            // Another network, so its list has none of the first scan's devices.
            next = Task.immediate { await self.discovery.scanNetwork(profile: Rig.away) }
            #expect(discovery.isScanning, "the next scan has started")
        }
        let task = try #require(next)
        await waitUntil({ self.watched.looks > looks }, timeout: waitLimit)
        #expect(watched.looks > looks, "the updater must have looked")
        return try await (task, scanStarted(number: counts.count))
    }

    func onScanEnd(_ act: @escaping @MainActor () -> Void) {
        withObservationTracking {
            _ = discovery.scanPhase
        } onChange: { [weak self] in
            // `scanPhase` goes idle right after `isScanning` goes false, in the same turn.
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.discovery.isScanning {
                    self.onScanEnd(act)
                } else {
                    act()
                }
            }
        }
    }

    func close() {
        listener.stop()
        defaults.removePersistentDomain(forName: suite)
    }

    /// Starts a scan and returns once it is waiting.
    func start(finding count: Int, on profile: NetworkProfile = Rig.home) async throws -> (task: Task<Void, Never>, gate: ScanGate) {
        counts.append(count)
        let number = counts.count
        let task = Task { await discovery.scanNetwork(profile: profile) }
        let gate = try await scanStarted(number: number)
        return (task, gate)
    }

    func scanStarted(number: Int) async throws -> ScanGate {
        await waitUntil({ self.gates.count >= number }, timeout: waitLimit)
        let gate = try #require(gates.count >= number ? gates[number - 1] : nil)
        await waitUntil({ gate.entered }, timeout: waitLimit)
        #expect(gate.entered)
        return gate
    }

    func untilDropped(_ count: Int) async {
        await waitUntil({ self.discovery.droppedScanCount >= count }, timeout: waitLimit)
        #expect(discovery.droppedScanCount == count)
    }

    func waitForCancel(_ gate: ScanGate) async {
        await waitUntil({ gate.cancelled }, timeout: waitLimit)
        #expect(gate.cancelled)
    }

    func finish(_ scan: (task: Task<Void, Never>, gate: ScanGate)) async {
        scan.gate.release()
        await scan.task.value
    }

    func scan(finding count: Int) async throws {
        let running = try await start(finding: count)
        await finish(running)
    }

    /// Lets the updater see what has happened so far. Too short a turn on a loaded runner could let
    /// a test miss a bug, but can't fail correct code.
    func updaterTurn() async {
        try? await Task.sleep(for: .milliseconds(100))
    }

    /// Makes `change` and returns once the updater has looked at what it left.
    func untilTheUpdaterLooks(after change: () -> Void) async {
        let before = watched.looks
        change()
        await waitUntil({ self.watched.looks > before }, timeout: waitLimit)
        #expect(watched.looks > before, "the updater must have looked")
    }

    /// Returns once the updater's last look found a scan running, or none.
    func untilTheUpdaterSees(scanning: Bool) async {
        await waitUntil({ self.watched.lastSeenScanning == scanning }, timeout: waitLimit)
        #expect(watched.lastSeenScanning == scanning, "the updater must have seen isScanning == \(scanning)")
    }

    /// The Timeline holds one "Scan Complete" per count, in order, and no other.
    func expectEntries(_ counts: [Int]) async throws {
        let titles = counts.map { "Scan Complete — \($0) \($0 == 1 ? "device" : "devices") found" }
        await waitUntil({ self.entries.last == titles.last && self.entries.count >= titles.count }, timeout: waitLimit)
        await updaterTurn()
        #expect(entries == titles)
    }

    var entries: [String] {
        events.events(ofType: .scanComplete).map(\.title)
    }

    private static func profile(_ interface: String, third: UInt32) -> NetworkProfile {
        let base: UInt32 = 0xC0A8_0000 | (third << 8)
        return NetworkProfile(
            interfaceName: interface, ipAddress: "192.168.\(third).2",
            network: NetworkUtilities.IPv4Network(
                networkAddress: base, broadcastAddress: base | 0xFF, interfaceAddress: base | 2, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi
        )
    }
}

/// The real service as the updater sees it, counting its looks.
@MainActor
private final class MockWatchedDiscovery: DeviceDiscoveryServiceProtocol {
    private let service: DeviceDiscoveryService
    private(set) var looks = 0
    private(set) var lastSeenScanning: Bool?

    init(_ service: DeviceDiscoveryService) {
        self.service = service
    }

    var lastScanDate: Date? {
        looks += 1
        return service.lastScanDate
    }

    var isScanning: Bool {
        looks += 1
        lastSeenScanning = service.isScanning
        return service.isScanning
    }

    var discoveredDevices: [DiscoveredDevice] { service.discoveredDevices }
    var completedScanDevices: [DiscoveredDevice] { service.completedScanDevices }
    var completedScanToken: JoinToken? { service.completedScanToken }
    var droppedScanCount: Int { service.droppedScanCount }
    var lastScanIsCurrent: Bool { service.lastScanIsCurrent }
    var lastScanLackedNetwork: Bool { service.lastScanLackedNetwork }
    var scanProgress: Double { service.scanProgress }
    var scanPhase: ScanDisplayPhase { service.scanPhase }
    func retractScan(_ token: JoinToken) -> Bool { service.retractScan(token) }
    func cachedDevices(for profile: NetworkProfile?) -> [DiscoveredDevice] { service.cachedDevices(for: profile) }
    func scanNetwork(subnet: String?) async { await service.scanNetwork(subnet: subnet) }
    func scanNetwork(profile: NetworkProfile?) async { await service.scanNetwork(profile: profile) }
    func stopScan() { service.stopScan() }
}

/// Finishes a scan of three while the live list already shows one other device.
@MainActor
@Observable
private final class MockMovedOnDiscovery: DeviceDiscoveryServiceProtocol {
    private(set) var discoveredDevices: [DiscoveredDevice] = []
    private(set) var completedScanDevices: [DiscoveredDevice] = []
    private(set) var lastScanDate: Date?
    let isScanning = false
    let scanProgress = 0.0
    let scanPhase = ScanDisplayPhase.idle

    func finishThree() {
        completedScanDevices = (0 ..< 3).map(Self.device)
        discoveredDevices = [Self.device(9)]
        lastScanDate = Date()
    }

    private static func device(_ host: Int) -> DiscoveredDevice {
        DiscoveredDevice(
            ipAddress: "192.168.50.\(10 + host)", hostname: nil, vendor: nil, macAddress: nil, latency: 1, discoveredAt: Date(), source: .local
        )
    }

    func cachedDevices(for _: NetworkProfile?) -> [DiscoveredDevice] { [] }
    nonisolated func scanNetwork(subnet _: String?) async {}
    nonisolated func scanNetwork(profile _: NetworkProfile?) async {}
    func stopScan() {}
}

@MainActor
private final class ScanGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var isOpen = false
    private(set) var entered = false
    private(set) var cancelled = false

    func cancel() {
        cancelled = true
    }

    func wait() async {
        entered = true
        guard !isOpen else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}

private struct HeldScanPhase: ScanPhase {
    let id: ScanPhaseID = .arp
    let displayName = "Held scan"
    let weight = 1.0
    let count: Int
    let gate: ScanGate

    func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
        // Inside whichever of the two fixture networks is scanned.
        for host in 0 ..< count {
            for third in [50, 60] where context.subnetFilter("192.168.\(third).\(10 + host)") {
                await accumulator.upsert(DiscoveredDevice(
                    ipAddress: "192.168.\(third).\(10 + host)", hostname: nil, vendor: nil, macAddress: nil,
                    latency: 1, discoveredAt: Date(), source: .local
                ))
            }
        }
        await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            Task { await gate.cancel() }
        }
        await onProgress(1)
    }
}
