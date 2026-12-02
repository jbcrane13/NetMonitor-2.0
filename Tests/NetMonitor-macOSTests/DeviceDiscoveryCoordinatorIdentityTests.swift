import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import Testing
@testable import NetMonitor_macOS

/// #628 PR B: on the Mac, a scan is saved to device rows only once the same-subnet network it ran on
/// is identified by its router hint; while it isn't, the network's saved rows read as history.
@Suite("DeviceDiscoveryCoordinator network identity (#628 PR B)", .serialized, .drainsScans)
@MainActor
struct DeviceDiscoveryCoordinatorIdentityTests {
    let keyA = RouterKey(["aaaa"])
    let keyB = RouterKey(["bbbb"])
    let base = DeviceDiscoveryCoordinatorReconcileTests()

    final class Box: @unchecked Sendable {
        var hint: RouterHintStatus = .absent
        var detections = 0
        var devices: [DiscoveredDevice] = []
        /// Holds the fixture scans until released, to act while the probe runs.
        var holds = false
        var gates: [CheckedContinuation<Void, Never>] = []
        var scans = 0
        /// What the fixture's controller-inventory phase (UniFi's ID) adds: names for answering addresses.
        var inventory: [DiscoveredDevice] = []
        /// The last pipeline's inputs, to call its Bonjour stop.
        var lastInputs: ScanPipelineInputs?

        @MainActor
        func scan() async -> [DiscoveredDevice] {
            scans += 1
            if holds {
                await withCheckedContinuation { gates.append($0) }
            }
            return devices
        }

        @MainActor
        func release() {
            holds = false
            let waiting = gates
            gates = []
            waiting.forEach { $0.resume() }
        }
    }

    struct FixturePhase: ScanPhase, Sendable {
        let id: ScanPhaseID = "identityFixture"
        let displayName = "Identity fixture"
        let weight: Double = 1.0
        let devices: @Sendable () async -> [DiscoveredDevice]

        func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            for device in await devices() {
                await accumulator.upsert(device)
            }
            await onProgress(1)
        }
    }

    /// Stands in for `UniFiInventoryPhase`: a controller's list, by address, with its own names.
    struct InventoryPhase: ScanPhase, Sendable {
        let id: ScanPhaseID = .unifiInventory
        let displayName = "Inventory fixture"
        let weight: Double = 1.0
        let devices: @Sendable () async -> [DiscoveredDevice]

        func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            for device in await devices() {
                await accumulator.upsert(device, confirmsPresence: false)
            }
            await onProgress(1)
        }
    }

    @MainActor
    struct Setup {
        let coordinator: DeviceDiscoveryCoordinator
        let identity: NetworkIdentityController
        let manager: NetworkProfileManager
        let join: NetworkJoinClock
        let context: ModelContext
        let container: ModelContainer
        let store: NetworkIdentityStore
        var local: UUID { manager.localProfile?.id ?? UUID() }
    }

    func setUp(
        _ box: Box, legacy: [String: UUID] = [:],
        fetch: @escaping @MainActor (ModelContext) throws -> [LocalDevice] = ScanReconciler.fetchAllRows
    ) throws -> Setup {
        let (container, context) = try base.makeStore()
        let live = NetworkProfile(
            interfaceName: "en0", ipAddress: "192.168.1.10",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC0A8_0100, broadcastAddress: 0xC0A8_01FF, interfaceAddress: 0xC0A8_010A, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi
        )
        let manager = NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [live] })
        let join = NetworkJoinClock.forTests
        let dir = FileManager.default.temporaryDirectory.appending(path: "mac-identity-\(UUID().uuidString)", directoryHint: .isDirectory)
        let store = NetworkIdentityStore(directory: dir, defaults: InMemoryDefaults(), legacyNetworks: { legacy }, reservedIDs: { [] })
        let devices = box
        let coordinator = DeviceDiscoveryCoordinator(
            modelContext: context,
            bonjourScanner: BonjourDiscoveryService(),
            networkProfileManager: manager,
            pipelineFactory: { inputs in
                devices.lastInputs = inputs
                let phase = FixturePhase(devices: { await devices.scan() })
                let inventory = InventoryPhase(devices: { await MainActor.run { devices.inventory } })
                return ScanPipeline(steps: [
                    ScanPipeline.Step(phases: [phase], concurrent: false), ScanPipeline.Step(phases: [inventory], concurrent: false)
                ])
            },
            portChecker: { _, _, _ in false },
            scanHistory: .forTesting(),
            reconcilerFetch: fetch,
            dispatcher: DeviceEventDispatcher(),
            joinClock: join,
            gatewayIP: { "192.168.1.1" }
        )
        let identity = NetworkIdentityController(
            store: store, clock: join, readHint: { _ in box.hint },
            probe: { [weak coordinator] legacy, _ in await coordinator?.identificationProbe(legacy: legacy) },
            requestDetection: { box.detections += 1 }
        )
        coordinator.identity = identity
        manager.localNetworkIdentity = { identity.resolveID(group: $0, defaultID: $1) }
        manager.detectLocalNetwork()
        let setup = Setup(
            coordinator: coordinator, identity: identity, manager: manager, join: join, context: context, container: container, store: store
        )
        ScanDrainScope.current?.add(setup)
        return setup
    }

    private func row(_ setup: Setup, _ ip: String, _ name: String) throws -> LocalDevice {
        let row = LocalDevice(ipAddress: ip, macAddress: "", hostname: name, networkProfileID: setup.local)
        setup.context.insert(row)
        try setup.context.save()
        return row
    }

    @Test func aScanWhileTheQuestionIsOpenIsNotSavedAndTheRowsAreHistory() throws {
        let box = Box()
        box.hint = .present(keyA)
        let setup = try setUp(box)
        let home = setup.local
        _ = try row(setup, "192.168.1.20", "office-printer")
        _ = setup.coordinator.commitScan(
            [DeviceDiscoveryCoordinatorReconcileTests.engine("192.168.1.20", "office-printer")], profileID: home, now: Date(),
            token: setup.join.token(for: nil)
        )
        #expect(setup.coordinator.lastScanTime(for: home) != nil)

        // Another router on the same subnet: which network is this?
        box.hint = .present(keyB)
        setup.manager.detectLocalNetwork()
        #expect(setup.identity.question == .whichNetwork(group: NetworkGroup(interface: "en0", subnet: "192.168.1.0/24"), key: keyB, options: [home]))
        let commit = setup.coordinator.commitScan(
            [DeviceDiscoveryCoordinatorReconcileTests.engine("192.168.1.20", "someone-elses-printer")], profileID: home,
            now: Date().addingTimeInterval(60), token: setup.join.token(for: nil)
        )
        #expect(commit == .held)
        #expect(try setup.context.fetch(FetchDescriptor<LocalDevice>()).map(\.hostname) == ["office-printer"])
        #expect(setup.coordinator.replacementScans.attempts == 0)
        let presence = setup.coordinator.presence()
        #expect(presence.isHeld(home))
        let saved = try #require(setup.coordinator.discoveredDevices.first)
        #expect(presence.freshness(of: saved) == .notCheckedRecently)
    }

    /// Ask reads the network's last scan through the held snapshot: a held network has none (#645).
    @Test func askSeesNoCurrentScanForAHeldNetwork() throws {
        let box = Box()
        box.hint = .present(keyA)
        let setup = try setUp(box)
        let home = setup.local
        _ = try row(setup, "192.168.1.20", "office-printer")
        _ = setup.coordinator.commitScan(
            [DeviceDiscoveryCoordinatorReconcileTests.engine("192.168.1.20", "office-printer")], profileID: home, now: Date(),
            token: setup.join.token(for: nil)
        )
        #expect(setup.coordinator.presentedLastScan(for: home) != nil)
        box.hint = .present(keyB)
        setup.manager.detectLocalNetwork()
        #expect(setup.coordinator.presentedLastScan(for: home) == nil)
        #expect(setup.coordinator.lastScanTime(for: home) != nil, "the record itself stays")
    }

    /// The Mac moves to a same-subnet site with no path update: the commit's router re-read catches
    /// it, holds the rows at once, and asks for one detection.
    @Test func aRouterMismatchAtCommitWithNoPathEventHoldsTheRowsAndAsksForOneDetection() throws {
        let box = Box()
        box.hint = .present(keyA)
        let setup = try setUp(box)
        let home = setup.local
        _ = try row(setup, "192.168.1.20", "office-printer")

        box.hint = .present(keyB)
        let token = setup.join.token(for: nil)
        let commit = setup.coordinator.commitScan(
            [DeviceDiscoveryCoordinatorReconcileTests.engine("192.168.1.20", "someone-elses-printer")], profileID: home, now: Date(), token: token
        )
        #expect(commit == .held)
        #expect(setup.coordinator.presence().isHeld(home))
        #expect(try setup.context.fetch(FetchDescriptor<LocalDevice>()).map(\.hostname) == ["office-printer"])
        _ = setup.coordinator.commitScan([], profileID: home, now: Date(), token: token)
        #expect(box.detections == 1)
    }

    /// Detail probes (ping, ports, services) take a token on the row's network: refused while held.
    @Test func aDetailProbeOnAHeldNetworkMayNotWrite() throws {
        let box = Box()
        box.hint = .present(keyA)
        let setup = try setUp(box)
        let home = setup.local
        #expect(setup.coordinator.mayWrite(setup.join.token(for: home)))
        box.hint = .present(keyB)
        setup.manager.detectLocalNetwork()
        #expect(!setup.coordinator.mayWrite(setup.join.token(for: home)))
        let question = try #require(setup.identity.question)
        setup.identity.answer(.same(home), to: question)
        setup.manager.detectLocalNetwork()
        #expect(setup.coordinator.mayWrite(setup.join.token(for: home)))
    }

    /// A network that settles after a hold is scanned once: the held scan saved nothing.
    @Test func identificationSettlingStartsOneScan() async throws {
        let box = Box()
        box.hint = .present(keyA)
        let setup = try setUp(box)
        let home = setup.local
        box.hint = .present(keyB)
        setup.manager.detectLocalNetwork()
        let question = try #require(setup.identity.question)
        box.devices = [DeviceDiscoveryCoordinatorReconcileTests.engine("192.168.1.20", "office-printer")]
        setup.identity.answer(.same(home), to: question)
        #expect(!setup.coordinator.isScanning)
        setup.manager.detectLocalNetwork()
        await waitUntil { setup.coordinator.lastScanTime(for: home) != nil }
        #expect(setup.coordinator.lastScanTime(for: home) != nil)
    }

    /// A legacy network with no saved devices has no history to mix: it binds quietly.
    @Test func aLegacyNetworkWithNoSavedDevicesIsClear() async throws {
        let box = Box()
        let legacy = UUID()
        let setup = try setUp(box, legacy: ["en0|192.168.1.0/24": legacy])
        box.devices = [DeviceDiscoveryCoordinatorReconcileTests.engine("192.168.1.1", "rt-ax86u-7c10")]
        #expect(await setup.coordinator.identificationProbe(legacy: legacy) == true)
    }

    /// #649: the saved-device fetch fails during the probe. That isn't "no saved devices": the probe is
    /// inconclusive, so nothing is approved and the question is asked. The fetch is injected through the
    /// coordinator's `reconcilerFetch` seam; before the fix the probe read rows with `try? … ?? []`,
    /// which turns the failure into an empty history.
    @Test func aFailedSavedDeviceFetchApprovesNothingAndAsks() async throws {
        final class StoreSwitch { var isDown = false }
        struct StoreUnavailable: Error {}
        let fetchState = StoreSwitch()
        let box = Box()
        let legacy = UUID()
        box.hint = .present(keyA)
        box.holds = true
        let setup = try setUp(box, legacy: ["en0|192.168.1.0/24": legacy]) { context in
            if fetchState.isDown {
                throw StoreUnavailable()
            }
            return try ScanReconciler.fetchAllRows(context)
        }
        await waitUntil { !box.gates.isEmpty }
        fetchState.isDown = true
        box.devices = [DeviceDiscoveryCoordinatorReconcileTests.engine("192.168.1.1", "another-router")]
        box.release()
        await setup.identity.probeTask?.value

        #expect(setup.store.contents.approvals.isEmpty)
        let group = NetworkGroup(interface: "en0", subnet: "192.168.1.0/24")
        #expect(setup.identity.question == .isLegacy(group: group, key: keyA, record: legacy))
        #expect(!setup.identity.authorizes(legacy))
    }

    /// A scan asked for while the probe runs is refused (it would save nothing), and one runs once the
    /// network is identified (#645).
    @Test func aScanAskedForDuringIdentificationIsRefusedAndOneFollows() async throws {
        let box = Box()
        let legacy = UUID()
        box.hint = .present(keyA)
        box.holds = true
        let setup = try setUp(box, legacy: ["en0|192.168.1.0/24": legacy])
        #expect(setup.coordinator.isIdentifyingNetwork)
        await waitUntil { !box.gates.isEmpty }
        #expect(!setup.coordinator.rescan(.user(nil)))
        #expect(!setup.coordinator.rescan(.launch))
        #expect(!setup.coordinator.isScanning)
        // The paired iPhone gets the same answer.
        let handler = CompanionMessageHandler(
            modelContext: setup.context, monitoringSession: MonitoringSession(modelContext: setup.context), deviceDiscovery: setup.coordinator,
            wakeOnLanService: WakeOnLANService(), icmpService: ICMPMonitorService(), networkProfileManager: setup.manager,
            insightService: UnavailableInsightService(), companionModel: UnavailableCompanionModel(), modelAdmission: ModelAdmission()
        )
        let reply = await handler.handle(.command(CommandPayload(action: .scanDevices)), from: UUID(), authorization: .always)
        guard case .toolResult(let result) = reply else {
            Issue.record("no tool result")
            return
        }
        #expect(result.success)
        #expect(result.result == "Identifying which network this is: a scan follows")

        box.devices = [DeviceDiscoveryCoordinatorReconcileTests.engine("192.168.1.20", "office-printer")]
        box.release()
        await setup.identity.probeTask?.value
        #expect(setup.identity.authorizes(legacy))
        await waitUntil { setup.coordinator.lastScanTime(for: legacy) != nil }
        #expect(setup.coordinator.lastScanTime(for: legacy) != nil)
    }

    /// #648: a Start over refused because the file can't be read right now says so and asks to try
    /// again; otherwise the paused card explains Start over.
    @Test func aRefusedStartOverAsksToTryAgain() {
        #expect(NetworkIdentityCard.pausedDetail(startOverUnreadable: true).hasPrefix(
            "Its saved file can't be read right now, so nothing was changed. Try again in a moment"
        ))
        #expect(NetworkIdentityCard.pausedDetail(startOverUnreadable: true).contains("kept aside"))
        // Round 2: the attempt after the wait sets the file aside, and says so.
        #expect(NetworkIdentityCard.rebuiltDetail.contains("the old file was kept aside and network recognition was rebuilt"))
        #expect(NetworkIdentityCard.pausedDetail(startOverUnreadable: false).hasPrefix("Its saved file couldn't be read"))
    }

    /// An option is named by what it holds, never by the generated name alone (#645).
    @Test func optionsAreNamedByTheirDevicesAndLastScan() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let summary = IdentityOptionSummary(savedDevices: 12, lastScanned: now.addingTimeInterval(-3 * 86400), name: nil)
        #expect(NetworkIdentityCard.describe(summary, now: now) == "12 saved devices · last scanned 3 days ago")
        let named = IdentityOptionSummary(savedDevices: 1, lastScanned: nil, name: "Home office")
        #expect(NetworkIdentityCard.describe(named, now: now) == "Home office · 1 saved device · never scanned")
    }

    /// #645 thread: a controller's inventory may be another site's (a reachable UniFi controller of
    /// the old site). The probe matches only what the network itself answers, never inventory names.
    @Test func theProbeIgnoresControllerInventory() async throws {
        let box = Box()
        let legacy = UUID()
        let setup = try setUp(box, legacy: ["en0|192.168.1.0/24": legacy])
        let saved = [("192.168.1.1", "rt-ax86u-7c10"), ("192.168.1.20", "office-printer"), ("192.168.1.30", "backup-nas")]
        for (ip, name) in saved {
            setup.context.insert(LocalDevice(ipAddress: ip, macAddress: "", hostname: name, networkProfileID: legacy))
        }
        try setup.context.save()
        // This network answers at the same addresses with no names; only the inventory has them.
        box.devices = saved.map { DeviceDiscoveryCoordinatorReconcileTests.engine($0.0, nil) }
        box.inventory = saved.map { DeviceDiscoveryCoordinatorReconcileTests.engine($0.0, $0.1) }
        #expect(await setup.coordinator.identificationProbe(legacy: legacy) == false)
    }

    /// The identification probe scans and compares, and never reconciles, records or publishes.
    @Test func theIdentificationProbeNeverWrites() async throws {
        let box = Box()
        let legacy = UUID()
        box.hint = .absent
        let setup = try setUp(box, legacy: ["en0|192.168.1.0/24": legacy])
        let saved = [("192.168.1.1", "rt-ax86u-7c10"), ("192.168.1.20", "office-printer"), ("192.168.1.30", "backup-nas")]
        for (ip, name) in saved {
            let row = LocalDevice(ipAddress: ip, macAddress: "", hostname: name, networkProfileID: legacy)
            row.lastSeen = Date(timeIntervalSince1970: 1_000)
            setup.context.insert(row)
        }
        try setup.context.save()
        box.devices = saved.map { DeviceDiscoveryCoordinatorReconcileTests.engine($0.0, $0.1) }

        let clear = await setup.coordinator.identificationProbe(legacy: legacy)
        #expect(clear == true)
        let rows = try setup.context.fetch(FetchDescriptor<LocalDevice>())
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0.lastSeen == Date(timeIntervalSince1970: 1_000) })
        #expect(setup.coordinator.lastScanTime(for: legacy) == nil)

        box.devices = [DeviceDiscoveryCoordinatorReconcileTests.engine("192.168.1.1", "another-router")]
        #expect(await setup.coordinator.identificationProbe(legacy: legacy) == false)
    }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

// MARK: - No scan outlives its test (#673)

/// The setups a test made, so its scans and probes end before the test returns: a scan that
/// reconciles after the test's in-memory store is freed traps in SwiftData (#673).
enum ScanDrainScope {
    /// The running test's drain; nonisolated, so the trait can bind it outside the main actor.
    @TaskLocal static var current: ScanDrain?
}

@MainActor
final class ScanDrain {
    private var setups: [DeviceDiscoveryCoordinatorIdentityTests.Setup] = []

    func add(_ setup: DeviceDiscoveryCoordinatorIdentityTests.Setup) {
        setups.append(setup)
    }

    /// Cancels and awaits every probe and scan, until none is left (a probe's end can start a scan).
    func drain() async {
        for setup in setups {
            for _ in 0 ..< 20 {
                let probe = setup.identity.probeTask
                let scan = setup.coordinator.scanTask
                guard probe != nil || scan != nil || setup.coordinator.isScanning else { break }
                probe?.cancel()
                await probe?.value
                setup.coordinator.stopScan()
                await scan?.value
                await Task.yield()
            }
        }
        setups = []
    }
}

/// Runs each test with a ``ScanDrain`` and drains it when the test ends, whether it passed or threw.
struct DrainsScansTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        guard testCase != nil else {
            try await function()
            return
        }
        let drain = await ScanDrain()
        try await ScanDrainScope.$current.withValue(drain) {
            do {
                try await function()
            } catch {
                await drain.drain()
                throw error
            }
            await drain.drain()
        }
    }
}

extension Trait where Self == DrainsScansTrait {
    /// Ends every scan and probe a test's setups started before the test returns (#673).
    static var drainsScans: Self { Self() }
}
