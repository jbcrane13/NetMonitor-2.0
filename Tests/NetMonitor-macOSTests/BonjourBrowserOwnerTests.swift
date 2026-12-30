import Testing
import Foundation
import SwiftData
import Synchronization
@testable import NetMonitor_macOS
@testable import NetMonitorCore
@testable import NetworkScanKit

/// #842: scans and identification probes share one Bonjour browser, and each stops only the browse
/// it started. The tests check browse state and fixture delivery without relying on LAN replies.
/// #847: a scan's end resets the scan state only while no newer scan has started.
@Suite("Scan ownership (#842, #847)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct BonjourBrowserOwnerTests {
    /// One pipeline's real Bonjour phase, with its cleanup held until released.
    @MainActor
    final class HeldPhase {
        /// The phase is browsing, so cancelling it now leads to its cleanup.
        private(set) var isBrowsing = false
        private(set) var reachedCleanup = false
        /// Whether the shared browser was running right after this phase's cleanup.
        private(set) var browserRunningAfterCleanup: Bool?
        private let cleanup = Gate()
        private let delivery = Gate()

        /// Read the browser's service list after the test allows delivery.
        func services(_ provider: (@Sendable () async -> [BonjourServiceInfo])?) async -> [BonjourServiceInfo] {
            isBrowsing = true
            guard let provider else { return [] }
            await delivery.wait()
            return await provider()
        }

        func holdCleanup() async {
            reachedCleanup = true
            await cleanup.wait()
        }

        func noteCleanedUp(browserRunning: Bool) {
            browserRunningAfterCleanup = browserRunning
        }

        func deliverService() {
            delivery.open()
        }

        func releaseCleanup() {
            cleanup.open()
        }
    }

    /// Ignores cancellation, as a DNS-SD callback does.
    @MainActor
    final class Gate {
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?

        var isWaiting: Bool { waiter != nil }

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiter = $0 }
        }

        func open() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }

    /// The phases in the order their pipelines were made.
    @MainActor
    final class HeldPhases {
        nonisolated fileprivate let fixtureBrowsers = Mutex<[EmittingFixtureBrowser]>([])

        fileprivate func liveFixtureBrowser(excluding previous: EmittingFixtureBrowser? = nil) -> EmittingFixtureBrowser? {
            fixtureBrowsers.withLock { $0.first { $0 !== previous && $0.isLive } }
        }

        private var phases: [HeldPhase] = []
        private var isReleased = false

        func add() -> HeldPhase {
            let phase = HeldPhase()
            phases.append(phase)
            if isReleased {
                release(phase)
            }
            return phase
        }

        func at(_ index: Int) -> HeldPhase? {
            phases.indices.contains(index) ? phases[index] : nil
        }

        /// Releases every phase, and any made later.
        func releaseAll() {
            isReleased = true
            phases.forEach(release)
        }

        private func release(_ phase: HeldPhase) {
            phase.deliverService()
            phase.releaseCleanup()
        }
    }

    @MainActor
    final class Setup {
        let coordinator: DeviceDiscoveryCoordinator
        let browser: BonjourDiscoveryService
        let phases: HeldPhases
        let otherNetwork: NetworkProfile
        let container: ModelContainer
        private let results: HeldResults?
        private var scans: [Task<Void, Never>] = []
        private var probe: Task<Bool?, Never>?

        fileprivate init(
            coordinator: DeviceDiscoveryCoordinator, browser: BonjourDiscoveryService, phases: HeldPhases,
            otherNetwork: NetworkProfile, results: HeldResults?, container: ModelContainer
        ) {
            self.coordinator = coordinator
            self.browser = browser
            self.phases = phases
            self.otherNetwork = otherNetwork
            self.results = results
            self.container = container
        }

        /// The running scan's task, kept so that ``finish()`` awaits it: `stopScan()` forgets it.
        func currentScan() throws -> Task<Void, Never> {
            let scan = try #require(coordinator.scanTask)
            scans.append(scan)
            return scan
        }

        func startProbe() -> Task<Bool?, Never> {
            let task = Task { await coordinator.identificationProbe(legacy: UUID()) }
            probe = task
            return task
        }

        /// Drains the probe and scans before the test's store is freed (#673).
        func finish() async {
            let deadline = ContinuousClock.now + .seconds(15)
            defer { browser.stopDiscovery() }
            // Scan and probe completions can otherwise start queued work during teardown.
            coordinator.queuedManual = nil
            coordinator.localScanQueued = false
            if let scan = coordinator.scanTask, !scans.contains(scan) {
                scans.append(scan)
            }
            coordinator.stopScan()
            probe?.cancel()
            scans.forEach { $0.cancel() }
            results?.release()
            phases.releaseAll()

            if let probe {
                await drain(probe, retaining: container, by: deadline, named: "Probe")
            }
            for (index, scan) in scans.enumerated() {
                await drain(scan, retaining: container, by: deadline, named: "Scan \(index + 1)")
            }
        }
    }

    /// Runs `body`, then ends what it started, whether it passed or threw. `results`, if given, holds
    /// the first scan's results; `service` is what every later scan's browser can find.
    func withSetup(
        holding results: HeldResults? = nil, finding service: BonjourServiceInfo? = nil, _ body: @MainActor (Setup) async throws -> Void
    ) async throws {
        let setup = try makeSetup(holding: results, finding: service)
        do {
            try await body(setup)
        } catch {
            await setup.finish()
            throw error
        }
        await setup.finish()
    }

    private func makeSetup(holding results: HeldResults?, finding service: BonjourServiceInfo?) throws -> Setup {
        // A grouped detail also hosts the Interfaces card's query for monitoring targets.
        let schema = Schema([LocalDevice.self, NetworkTarget.self, TargetMeasurement.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext
        let live = NetworkProfile(
            interfaceName: "en0", ipAddress: "192.168.1.10",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC0A8_0100, broadcastAddress: 0xC0A8_01FF, interfaceAddress: 0xC0A8_010A, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi
        )
        let manager = NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [live] })
        let otherNetwork = try #require(manager.addProfile(gateway: "10.0.0.1", subnet: "10.0.0.0/24", name: "Lab"))
        let phases = HeldPhases()
        let browser = BonjourDiscoveryService(makeBrowser: { type, report in
            guard let service, type == service.type else { return NoOpScanBrowser() }
            let fixture = EmittingFixtureBrowser(report: report)
            phases.fixtureBrowsers.withLock { $0.append(fixture) }
            return fixture
        })
        let coordinator = DeviceDiscoveryCoordinator(
            modelContext: context,
            bonjourScanner: browser,
            networkProfileManager: manager,
            localInterfaces: { [(live.interfaceName, live.ipAddress)] },
            pipelineFactory: { inputs in
                let isFirst = MainActor.assumeIsolated { phases.at(0) == nil }
                let held = MainActor.assumeIsolated { phases.add() }
                let phase = BonjourScanPhase(
                    serviceProvider: { await held.services(isFirst || service == nil ? nil : inputs.bonjourServiceProvider) },
                    stopProvider: {
                        await held.holdCleanup()
                        await inputs.bonjourStopProvider()
                        await held.noteCleanedUp(browserRunning: browser.isDiscovering)
                    },
                    resolver: { _ in BonjourResolution(hostTarget: fixtureServiceAddress, port: 7000) },
                    addressResolver: unexpectedFixtureAddressLookup,
                    deviceInfoQuery: unexpectedFixtureDeviceInfoLookup
                )
                guard isFirst, let results else {
                    return ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])
                }
                return ScanPipeline(steps: [ScanPipeline.Step(phases: [phase, HoldResultsPhase(results: results)], concurrent: true)])
            },
            portChecker: { _, _, _ in false },
            scanHistory: .forTesting(),
            dispatcher: DeviceEventDispatcher(),
            joinClock: .forTests,
            gatewayIP: { "192.168.1.1" }
        )
        return Setup(
            coordinator: coordinator, browser: browser, phases: phases, otherNetwork: otherNetwork, results: results, container: container
        )
    }
}

extension BonjourBrowserOwnerTests {
    /// A cancelled scan's task ends by reading its results. Holding them makes it end after the
    /// replacement's browser started; otherwise the order depends on how long starting a scan takes.
    @Test func aReplacedScansLateTaskLeavesTheReplacementsBrowserRunning() async throws {
        let results = HeldResults()
        try await withSetup(holding: results) { setup in
            #expect(setup.coordinator.rescan(.user(setup.otherNetwork)))
            try await waitUntil("the first scan browses, its results held") {
                setup.phases.at(0)?.isBrowsing == true && results.isHeld
            }
            let replaced = try setup.currentScan()
            #expect(setup.coordinator.rescan(.networkChanged))
            try await waitUntil("the replacement browses") { setup.phases.at(1)?.isBrowsing == true }
            #expect(setup.browser.isDiscovering)

            try #require(!results.timedOut, "the replaced scan is still held")
            results.release()
            try #require(await ends(replaced), "the replaced scan ends")
            #expect(setup.browser.isDiscovering)
        }
    }

    /// The replacement's browser finds a device only after the old phase's cleanup, and the scan
    /// reports it. The device's model is in its TXT record, so nothing asks the network for it.
    @Test func aReplacedScansLatePhaseLeavesTheReplacementDiscovering() async throws {
        let service = BonjourServiceInfo(name: "Living Room", type: "_airplay._tcp", domain: "local.", txtRecord: ["model": "AppleTV14,1"])
        try await withSetup(finding: service) { setup in
            #expect(setup.coordinator.rescan(.user(setup.otherNetwork)))
            try await waitUntil("the first scan browses and its fixture browser starts") {
                setup.phases.at(0)?.isBrowsing == true && setup.phases.liveFixtureBrowser() != nil
            }
            let originalBrowser = try #require(setup.phases.liveFixtureBrowser())
            let replaced = try setup.currentScan()
            #expect(setup.coordinator.rescan(.networkChanged))
            let replacement = try setup.currentScan()
            try #require(await ends(replaced), "the replaced scan ends")
            try await waitUntil("the old phase is in its cleanup and the replacement browses") {
                setup.phases.at(0)?.reachedCleanup == true && setup.phases.at(1)?.isBrowsing == true
            }
            #expect(setup.coordinator.discoveredDevices.isEmpty)
            let replacementGeneration = setup.browser.generation
            let replacementPhase = try #require(setup.phases.at(1))

            setup.phases.at(0)?.releaseCleanup()
            try await waitUntil("the old phase cleaned up") { setup.phases.at(0)?.browserRunningAfterCleanup != nil }
            #expect(setup.phases.at(0)?.browserRunningAfterCleanup == true)

            try await waitUntil("the original fixture browser is cancelled") { !originalBrowser.isLive }
            try await waitUntil("the replacement fixture browser starts") {
                setup.phases.liveFixtureBrowser(excluding: originalBrowser) != nil
            }
            let replacementBrowser = try #require(setup.phases.liveFixtureBrowser(excluding: originalBrowser))
            let change = BonjourChange(
                kind: .added, name: service.name, type: service.type, domain: service.domain, txtRecords: service.txtRecord
            )
            try #require(replacementBrowser.emit(change), "the replacement browser instance delivers while live")
            try await waitUntil("the browser receives the fixture") { setup.browser.discoveredServices.contains { $0.name == service.name } }
            #expect(setup.browser.generation == replacementGeneration, "the replacement browser receives the fixture")
            replacementPhase.deliverService()
            // The replacement's own cleanup still stops its browser.
            replacementPhase.releaseCleanup()
            try #require(await ends(replacement), "the replacement ends")
            #expect(replacementPhase.browserRunningAfterCleanup == false)
            try await waitUntil("the replacement fixture browser is cancelled") { !replacementBrowser.isLive }
            #expect(setup.coordinator.discoveredDevices.map(\.ipAddress) == [fixtureServiceAddress], "the replacement reports the device")
        }
    }

    /// With no new scan, cancelling still stops the browser: at once from `stopScan()`, and from the
    /// scan's own cleanup when only its task is cancelled. The phase's cleanup is held throughout.
    @Test(arguments: [true, false])
    func aCancelledScanWithNoReplacementStopsItsBrowser(usingStopScan: Bool) async throws {
        try await withSetup { setup in
            #expect(setup.coordinator.rescan(.user(setup.otherNetwork)))
            try await waitUntil("the scan browses") { setup.phases.at(0)?.isBrowsing == true }
            #expect(setup.browser.isDiscovering)
            let scan = try setup.currentScan()
            if usingStopScan {
                setup.coordinator.stopScan()
                #expect(!setup.browser.isDiscovering, "stopped at once")
            } else {
                scan.cancel()
            }
            try #require(await ends(scan), "a cancelled scan ends while its phase is still in its cleanup")
            #expect(!setup.browser.isDiscovering)
            #expect(!setup.coordinator.isScanning)
            #expect(setup.phases.at(0)?.browserRunningAfterCleanup == nil, "the phase hadn't cleaned up yet")
        }
    }

    @Test func aReplacedScansEndLeavesTheReplacementScanning() async throws {
        try await withSetup { setup in
            #expect(setup.coordinator.rescan(.user(setup.otherNetwork)))
            try await waitUntil("the first scan browses") { setup.phases.at(0)?.isBrowsing == true }
            let replaced = try setup.currentScan()
            #expect(setup.coordinator.rescan(.networkChanged))
            let replacement = try setup.currentScan()
            try #require(await ends(replaced), "the replaced scan ends")
            #expect(setup.coordinator.isScanning)
            #expect(!setup.coordinator.rescan(.user(setup.otherNetwork)), "a scan is already running")
            #expect(setup.coordinator.scanTask == replacement)

            try await waitUntil("the replacement browses") { setup.phases.at(1)?.isBrowsing == true }
            setup.phases.at(1)?.releaseCleanup()
            try #require(await ends(replacement), "the replacement ends")
            #expect(!setup.coordinator.isScanning)
        }
    }

    @Test func aReplacedScansLateEndKeepsTheReplacementsLatency() async throws {
        let results = HeldResults()
        try await withSetup(holding: results) { setup in
            let coordinator = setup.coordinator
            #expect(coordinator.rescan(.user(setup.otherNetwork)))
            try await waitUntil("the first scan's results are held") { results.isHeld }
            let replaced = try setup.currentScan()
            #expect(coordinator.rescan(.networkChanged))
            _ = try setup.currentScan()
            let network = try #require(coordinator.networkProfile?.id)
            let row = LocalDevice(ipAddress: "192.168.1.50", macAddress: "AC:DE:48:00:00:A1", hostname: "tv", networkProfileID: network)
            coordinator.modelContext.insert(row)
            try coordinator.modelContext.save()
            coordinator.mergeSparseSnapshot(
                [DeviceDiscoveryCoordinatorReconcileTests.device("192.168.1.50", nil, mac: "AC:DE:48:00:00:A1", latency: 9)], profileID: network
            )
            #expect(coordinator.progressiveLatency[row.id] == 9)

            try #require(!results.timedOut, "the replaced scan is still held")
            results.release()
            try #require(await ends(replaced), "the replaced scan ends")
            #expect(coordinator.progressiveLatency[row.id] == 9)
        }
    }

    /// The local network's scan was queued while the first scan ran, as when its network settles.
    /// It runs after the scan that followed Stop, not on top of it, and only once.
    @Test func aStoppedScansEndLeavesTheQueuedScanWaitingForTheNextOne() async throws {
        try await withSetup { setup in
            let coordinator = setup.coordinator
            #expect(coordinator.rescan(.user(setup.otherNetwork)))
            try await waitUntil("the first scan browses") { setup.phases.at(0)?.isBrowsing == true }
            let stopped = try setup.currentScan()
            coordinator.localScanQueued = true
            coordinator.stopScan()
            #expect(coordinator.rescan(.user(setup.otherNetwork)))
            let next = try setup.currentScan()
            try #require(await ends(stopped), "the stopped scan ends")
            await letQueuedScansStart()
            #expect(coordinator.scanTask == next, "no scan started on top of the running one")
            #expect(coordinator.localScanQueued, "the queued scan still waits")

            try await waitUntil("the next scan browses") { setup.phases.at(1)?.isBrowsing == true }
            #expect(setup.phases.at(2) == nil)
            setup.phases.at(1)?.releaseCleanup()
            try #require(await ends(next), "the next scan ends")
            try await waitUntil("the queued scan browses") { setup.phases.at(2)?.isBrowsing == true }
            #expect(coordinator.networkProfile?.id == coordinator.networkProfileManager.localProfile?.id)
            #expect(!coordinator.localScanQueued)

            let queued = try setup.currentScan()
            setup.phases.at(2)?.releaseCleanup()
            try #require(await ends(queued), "the queued scan ends")
            await letQueuedScansStart()
            #expect(!coordinator.isScanning, "the queued scan ran once")
            #expect(setup.phases.at(3) == nil)
        }
    }

    @Test func anEndedProbesLatePhaseLeavesTheNextScansBrowserRunning() async throws {
        try await withSetup { setup in
            let probe = setup.startProbe()
            try await waitUntil("the probe browses") { setup.phases.at(0)?.isBrowsing == true }
            #expect(!setup.coordinator.rescan(.user(setup.otherNetwork)), "the scan waits for the probe")
            probe.cancel()
            try #require(await ends(probe), "the probe ends")
            #expect(await probe.value == nil, "a cancelled probe has no answer")
            try await waitUntil("the queued scan browses once the probe ends") { setup.phases.at(1)?.isBrowsing == true }

            setup.phases.at(0)?.releaseCleanup()
            try await waitUntil("the probe's phase cleaned up") { setup.phases.at(0)?.browserRunningAfterCleanup != nil }
            #expect(setup.phases.at(0)?.browserRunningAfterCleanup == true)
        }
    }

    @Test func stoppingScansLeavesAProbesBrowserRunning() async throws {
        try await withSetup { setup in
            let probe = setup.startProbe()
            try await waitUntil("the probe browses") { setup.phases.at(0)?.isBrowsing == true }
            setup.coordinator.stopScan()
            #expect(setup.browser.isDiscovering)
            probe.cancel()
            try #require(await ends(probe), "the probe ends")
            #expect(!setup.browser.isDiscovering, "the probe stops its own browse")
        }
    }

    @Test func anEndedProbeLeavesANewerBrowseRunning() async throws {
        try await withSetup { setup in
            let probe = setup.startProbe()
            try await waitUntil("the probe browses") { setup.phases.at(0)?.isBrowsing == true }
            setup.browser.startDiscovery()
            probe.cancel()
            try #require(await ends(probe), "the probe ends")
            #expect(setup.browser.isDiscovering)
        }
    }
}

/// Holds a scan's results by blocking their actor, on a thread of its own.
final class HeldResults: Sendable {
    private let executor = OwnThreadExecutor()
    private let semaphore = DispatchSemaphore(value: 0)
    private let state = Mutex((isHeld: false, timedOut: false))

    var isHeld: Bool { state.withLock { $0.isHeld } }
    var timedOut: Bool { state.withLock { $0.timedOut } }

    func hold(_ accumulator: ScanAccumulator) async {
        // An executor preference on the call alone isn't enough: a call to an idle actor stays on
        // the thread it is made from.
        await Task(executorPreference: executor) { await accumulator.hold(until: self) }.value
    }

    func release() {
        semaphore.signal()
    }

    fileprivate func block() {
        state.withLock { $0.isHeld = true }
        if semaphore.wait(timeout: .now() + 30) == .timedOut {
            state.withLock { $0.timedOut = true }
        }
    }
}

private final class OwnThreadExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "BonjourBrowserOwnerTests.hold")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

private extension ScanAccumulator {
    func hold(until results: HeldResults) {
        results.block()
    }
}

private struct HoldResultsPhase: ScanPhase {
    let id: ScanPhaseID = "holdResults"
    let displayName = "Hold results"
    let weight = 1.0
    let results: HeldResults

    func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
        await results.hold(accumulator)
    }
}

/// Lets the main actor run what a scan's end put on it: starting a queued scan.
@MainActor
private func letQueuedScansStart() async {
    for _ in 0 ..< 20 {
        await Task.yield()
    }
}

/// Fails the test, naming `what` it waited for, when `condition` isn't met in time.
@MainActor
func waitUntil(
    _ what: Comment, timeout: Duration = .seconds(15), sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition(), what, sourceLocation: sourceLocation)
}

/// Whether `task` ends in time. A task that ignores cancelling would hang a plain `await`, which a
/// time limit can't interrupt.
private func ends(_ task: Task<some Sendable, Never>, timeout: Duration = .seconds(15)) async -> Bool {
    await AsyncDeadline.run(for: timeout) {
        _ = await task.value
        return true
    } == true
}

// A test deadline can stop waiting while the task still uses its ModelContext (#673).
@MainActor
private func drain(
    _ task: Task<some Sendable, Never>, retaining container: ModelContainer, by deadline: ContinuousClock.Instant, named name: String
) async {
    if await ends(task, timeout: deadline - .now) { return }
    Task { @MainActor [container] in
        _ = await task.value
        withExtendedLifetime(container) {}
    }
    Issue.record("\(name) did not finish within the 15-second cleanup deadline")
}

private final class EmittingFixtureBrowser: BonjourBrowsing {
    private let live = Mutex(false)
    private let report: @Sendable ([BonjourChange]) -> Void

    init(report: @escaping @Sendable ([BonjourChange]) -> Void) {
        self.report = report
    }

    var isLive: Bool { live.withLock { $0 } }

    func start(queue _: DispatchQueue) {
        live.withLock { $0 = true }
    }

    func cancel() {
        live.withLock { $0 = false }
    }

    func emit(_ change: BonjourChange) -> Bool {
        let delivered = live.withLock { live in
            guard live else { return false }
            report([change])
            return true
        }
        if !delivered { Issue.record("The fixture browser must be live to deliver a result") }
        return delivered
    }
}

/// Where the fixture service resolves to, on the synthetic network.
private let fixtureServiceAddress = "192.168.1.77"

private let unexpectedFixtureAddressLookup: @Sendable (String) async -> [String] = { _ in
    Issue.record("The Bonjour ownership fixture should supply a numeric host address")
    return []
}

private let unexpectedFixtureDeviceInfoLookup: @Sendable (String) async -> String? = { _ in
    Issue.record("The Bonjour ownership fixture should supply its model in TXT")
    return nil
}
