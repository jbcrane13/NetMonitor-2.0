import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import Synchronization
import Testing
@testable import NetMonitor_macOS

/// #842: scans and identification probes share one Bonjour browser, and each stops only the browse
/// it started. "Still running" is `isDiscovering`: what a real browser finds depends on the network.
@Suite("Bonjour browser ownership (#842)", .serialized, .timeLimit(.minutes(1)))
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

        /// What the phase's browser found: `service` once delivered, if the browser still runs then.
        func services(_ service: BonjourServiceInfo?, from browser: BonjourDiscoveryService) async -> [BonjourServiceInfo] {
            isBrowsing = true
            guard let service else { return [] }
            await delivery.wait()
            return browser.isDiscovering ? [service] : []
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
        private let results: HeldResults?
        private let container: ModelContainer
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

        /// Ends every scan and the probe before the test's store is freed (#673). With everything
        /// released they end even if cancelling them doesn't work.
        func finish() async {
            results?.release()
            phases.releaseAll()
            probe?.cancel()
            _ = await probe?.value
            // The probe's end can start the scan that waited for it.
            for _ in 0 ..< 20 {
                await Task.yield()
                if let scan = coordinator.scanTask {
                    scans.append(scan)
                    coordinator.stopScan()
                }
            }
            for scan in scans {
                await scan.value
            }
            browser.stopDiscovery()
        }
    }

    /// Runs `body`, then ends what it started, whether it passed or threw. `results`, if given, holds
    /// the first scan's results; `service` is what every later scan's browser can find.
    private func withSetup(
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
        let (container, context) = try DeviceDiscoveryCoordinatorReconcileTests().makeStore()
        let live = NetworkProfile(
            interfaceName: "en0", ipAddress: "192.168.1.10",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC0A8_0100, broadcastAddress: 0xC0A8_01FF, interfaceAddress: 0xC0A8_010A, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi
        )
        let manager = NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [live] })
        let otherNetwork = try #require(manager.addProfile(gateway: "10.0.0.1", subnet: "10.0.0.0/24", name: "Lab"))
        let browser = BonjourDiscoveryService()
        let phases = HeldPhases()
        let coordinator = DeviceDiscoveryCoordinator(
            modelContext: context,
            bonjourScanner: browser,
            networkProfileManager: manager,
            pipelineFactory: { inputs in
                let isFirst = MainActor.assumeIsolated { phases.at(0) == nil }
                let held = MainActor.assumeIsolated { phases.add() }
                let phase = BonjourScanPhase(
                    serviceProvider: { await held.services(isFirst ? nil : service, from: browser) },
                    stopProvider: {
                        await held.holdCleanup()
                        await inputs.bonjourStopProvider()
                        await held.noteCleanedUp(browserRunning: browser.isDiscovering)
                    },
                    resolver: { _ in BonjourResolution(hostTarget: Self.serviceAddress, port: 7000) }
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

    /// Where the fixture service resolves to, on the local network.
    nonisolated private static let serviceAddress = "192.168.1.77"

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
            try await waitUntil("the first scan browses") { setup.phases.at(0)?.isBrowsing == true }
            let replaced = try setup.currentScan()
            #expect(setup.coordinator.rescan(.networkChanged))
            let replacement = try setup.currentScan()
            try #require(await ends(replaced), "the replaced scan ends")
            try await waitUntil("the old phase is in its cleanup and the replacement browses") {
                setup.phases.at(0)?.reachedCleanup == true && setup.phases.at(1)?.isBrowsing == true
            }
            #expect(setup.coordinator.discoveredDevices.isEmpty)

            setup.phases.at(0)?.releaseCleanup()
            try await waitUntil("the old phase cleaned up") { setup.phases.at(0)?.browserRunningAfterCleanup != nil }
            #expect(setup.phases.at(0)?.browserRunningAfterCleanup == true)

            setup.phases.at(1)?.deliverService()
            // The replacement's own cleanup still stops its browser.
            setup.phases.at(1)?.releaseCleanup()
            try #require(await ends(replacement), "the replacement ends")
            #expect(setup.phases.at(1)?.browserRunningAfterCleanup == false)
            #expect(setup.coordinator.discoveredDevices.map(\.ipAddress) == [Self.serviceAddress], "the replacement reports the device")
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
            #expect(setup.phases.at(0)?.browserRunningAfterCleanup == nil, "the phase hadn't cleaned up yet")
        }
    }

    @Test func anEndedProbesLatePhaseLeavesTheNextScansBrowserRunning() async throws {
        try await withSetup { setup in
            let probe = setup.startProbe()
            try await waitUntil("the probe browses") { setup.phases.at(0)?.isBrowsing == true }
            #expect(!setup.coordinator.rescan(.user(setup.otherNetwork)), "the scan waits for the probe")
            probe.cancel()
            try #require(await ends(probe), "the probe ends")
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
private final class HeldResults: Sendable {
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

/// Fails the test, naming `what` it waited for, when `condition` isn't met in time.
@MainActor
private func waitUntil(
    _ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition(), what, sourceLocation: sourceLocation)
}

/// Whether `task` ends in time. A task that ignores cancelling would hang a plain `await`, which a
/// time limit can't interrupt.
private func ends(_ task: Task<some Sendable, Never>) async -> Bool {
    await AsyncDeadline.run(for: .seconds(15)) {
        _ = await task.value
        return true
    } == true
}
