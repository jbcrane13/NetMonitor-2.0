import Foundation
import NetMonitorCore
import NetworkScanKit
import Observation
import SwiftData
import Testing
@testable import NetMonitor_iOS

/// How long a step may take before the test gives up: generous, so a loaded runner can't fail it.
private let waitLimit: Duration = .seconds(30)

/// The Timeline's "Scan Complete" is written for a scan that ran to the end, and for no other (#785).
/// The real discovery service and listener, with a fixture scan that waits until the test lets it go.
@Suite(.serialized)
@MainActor
struct ScanTimelineTests {
    @Test func aScanDroppedByAPathChangeIsNotLogged() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.listener.start()

        let dropped = try await rig.start(finding: 3)
        rig.clock.generation.advance()
        await rig.finish(dropped)
        #expect(rig.discovery.droppedScanCount == 1)

        try await rig.scan(finding: 2)
        try await rig.expectEntries([2])
    }

    @Test func aScanCancelledByJoiningAnotherNetworkIsNotLogged() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.listener.start()

        let first = try await rig.start(finding: 3)
        rig.counts.append(2)
        let rejoin = Task { await rig.discovery.rescanAfterNetworkChange(profile: Rig.away) }
        // The clock isn't advanced, so only the cancel keeps the first scan from being published:
        // hold it until the cancel has reached it.
        await rig.waitForCancel(first.gate)
        await first.gate.release()
        let second = try await rig.scanStarted(number: 2)
        await rig.listenerTurn()
        await second.release()
        await rejoin.value
        await first.task.value
        // Cancelled, not thrown away as stale.
        #expect(rig.discovery.droppedScanCount == 0)

        try await rig.expectEntries([2])
    }

    @Test(arguments: [false, true])
    func aScanTakenBackIsNotLoggedAgain(afterAnEarlierScan: Bool) async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.listener.start()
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
        #expect(rig.discovery.retractScan(token))
        await rig.listenerTurn()

        try await rig.scan(finding: 4)
        try await rig.expectEntries(logged + [4])
    }

    @Test func aStoppedScanIsNotLogged() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.listener.start()

        let stopped = try await rig.start(finding: 3)
        rig.discovery.stopScan()
        await rig.finish(stopped)
        await rig.listenerTurn()

        try await rig.scan(finding: 2)
        try await rig.expectEntries([2])
    }

    @Test func aFinishedScanIsLoggedWithItsOwnCountWhenTheNextStartsAtOnce() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.listener.start()

        try await rig.scan(finding: 3)
        // Another network, so the second scan starts with no list of its own.
        let second = try await rig.start(finding: 1, on: Rig.away)
        rig.discovery.stopScan()
        await rig.finish(second)
        try await rig.expectEntries([3])

        try await rig.scan(finding: 2)
        try await rig.expectEntries([3, 2])
    }

    @Test func aFinishedScanIsLoggedOnce() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.listener.start()

        try await rig.scan(finding: 3)

        try await rig.expectEntries([3])
    }

    @Test func aScanRunningAsTheListenerStartsIsLoggedOnce() async throws {
        let rig = try Rig()
        defer { rig.close() }

        let running = try await rig.start(finding: 3)
        rig.listener.start()
        await rig.finish(running)

        try await rig.expectEntries([3])
    }

    // MARK: - With the saved-row updater, the order of the two observers forced

    /// The updater saves, a path update arrives, then the listener looks.
    @Test func aSavedScanIsLoggedThoughThePathChangesBeforeTheListenerLooks() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.listener.start()

        try await rig.scan(finding: 3) {
            rig.updater.handleScanChange()
            rig.clock.generation.advance()
        }
        #expect(try rig.savedRows() == 3, "the scan was saved")
        #expect(rig.discovery.droppedScanCount == 0)

        try await rig.expectEntries([3])
    }

    /// A path update arrives, the updater takes the scan back, then the listener looks.
    @Test(arguments: [false, true])
    func aScanTakenBackBeforeTheListenerLooksIsNotLogged(afterAnEarlierScan: Bool) async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.listener.start()
        var logged: [Int] = []
        if afterAnEarlierScan {
            try await rig.scan(finding: 2) { rig.updater.handleScanChange() }
            logged = [2]
            try await rig.expectEntries(logged)
        }

        try await rig.scan(finding: 3) {
            rig.clock.generation.advance()
            rig.updater.handleScanChange()
        }
        #expect(rig.discovery.droppedScanCount == 1)
        await rig.listenerTurn()

        try await rig.scan(finding: 4) { rig.updater.handleScanChange() }
        try await rig.expectEntries(logged + [4])
    }

    /// A path update arrives, the listener looks, then the updater takes the scan back: its one
    /// entry stays (#1009), and the restored state adds none.
    @Test func aScanTakenBackAfterTheListenerLookedKeepsItsOneEntry() async throws {
        let rig = try Rig()
        defer { rig.close() }
        rig.listener.start()

        try await rig.scan(finding: 3) { rig.clock.generation.advance() }
        await rig.listenerTurn()
        rig.updater.handleScanChange()
        #expect(rig.discovery.droppedScanCount == 1)
        await rig.listenerTurn()

        try await rig.scan(finding: 4) { rig.updater.handleScanChange() }
        try await rig.expectEntries([3, 4])
    }

    /// The finished scan's count, although the live list already shows another (the next scan's).
    @Test func theEntryCountsTheFinishedScansOwnDevices() async throws {
        let events = SpyNetworkEventService()
        let discovery = LiveListMovedOn()
        let listener = EventListenerService(eventService: events, discoveryService: discovery, dispatcher: DeviceEventDispatcher())
        defer { listener.stop() }
        listener.start()

        discovery.finishThree()
        await waitUntil({ !events.events(ofType: .scanComplete).isEmpty }, timeout: waitLimit)

        #expect(events.events(ofType: .scanComplete).map(\.title) == ["Scan Complete — 3 devices found"])
    }
}

// MARK: - Rig

@MainActor
private final class Rig {
    static let home = profile("en0", third: 50)
    static let away = profile("en1", third: 60)

    let clock = NetworkJoinClock.forTests
    let events = SpyNetworkEventService()
    /// What each scan finds, in order.
    var counts: [Int] = []
    private var gates: [ScanGate] = []
    private let suite = "scan-timeline-\(UUID())"
    private let defaults: UserDefaults
    private let container: ModelContainer
    /// The updater saves in this container; kept, as SwiftData traps when a row outlives its store.
    private static var stores: [ModelContainer] = []

    /// The saved-row updater, never started: a test calls it where it wants it in the order.
    private(set) lazy var updater = DeviceRecordUpdater(
        discoveryService: discovery,
        reconciler: ScanReconciler(context: container.mainContext, history: ScanHistory(defaults: defaults)),
        currentNetworkProfileID: { nil }, joinClock: clock
    )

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
    private(set) lazy var listener = EventListenerService(
        eventService: events, discoveryService: discovery, dispatcher: DeviceEventDispatcher()
    )

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        let schema = Schema([LocalDevice.self, MonitoringTarget.self, ToolResult.self, SpeedTestResult.self, PairedMac.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        Self.stores.append(container)
    }

    func savedRows() throws -> Int {
        try container.mainContext.fetchCount(FetchDescriptor<LocalDevice>())
    }

    /// Runs a scan, and `ended` in the very turn it ends: after it is published and `isScanning` is
    /// false, before either observer's own turn.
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

    private func onScanEnd(_ act: @escaping @MainActor () -> Void) {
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
        let deadline = ContinuousClock.now + waitLimit
        while await !gate.entered, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.entered)
        return gate
    }

    func waitForCancel(_ gate: ScanGate) async {
        let deadline = ContinuousClock.now + waitLimit
        while await !gate.cancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.cancelled)
    }

    func finish(_ scan: (task: Task<Void, Never>, gate: ScanGate)) async {
        await scan.gate.release()
        await scan.task.value
    }

    func scan(finding count: Int) async throws {
        let running = try await start(finding: count)
        await finish(running)
    }

    /// Lets the listener see what has happened so far. Too short a turn on a loaded runner could let
    /// a test miss a bug, but can't fail correct code.
    func listenerTurn() async {
        try? await Task.sleep(for: .milliseconds(100))
    }

    /// The Timeline holds one "Scan Complete" per count, in order, and no other.
    func expectEntries(_ counts: [Int]) async throws {
        let titles = counts.map { "Scan Complete — \($0) \($0 == 1 ? "device" : "devices") found" }
        await waitUntil({ self.entries.last == titles.last && self.entries.count >= titles.count }, timeout: waitLimit)
        await listenerTurn()
        #expect(entries == titles)
    }

    private var entries: [String] {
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

/// Finishes a scan of three while the live list already shows one other device.
@MainActor
@Observable
private final class LiveListMovedOn: DeviceDiscoveryServiceProtocol {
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

private actor ScanGate {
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
