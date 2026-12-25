import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import Synchronization
import Testing
@testable import NetMonitor_macOS

/// #842: scans and identification probes share one Bonjour browser, and each stops only the browse
/// it started. "Still running" is `isDiscovering`: what a real browser finds depends on the network.
@Suite("Bonjour browser ownership (#842)", .serialized)
@MainActor
struct BonjourBrowserOwnerTests {
    /// One pipeline's real Bonjour phase, with no services and its cleanup held until released.
    @MainActor
    final class HeldPhase {
        /// The phase is browsing, so cancelling it now leads to its cleanup.
        private(set) var isBrowsing = false
        private(set) var reachedCleanup = false
        /// Whether the shared browser was running right after this phase's cleanup.
        private(set) var browserRunningAfterCleanup: Bool?
        private var isReleased = false
        private var waiter: CheckedContinuation<Void, Never>?

        func noteBrowsing() {
            isBrowsing = true
        }

        func holdCleanup() async {
            reachedCleanup = true
            guard !isReleased else { return }
            await withCheckedContinuation { waiter = $0 }
        }

        func noteCleanedUp(browserRunning: Bool) {
            browserRunningAfterCleanup = browserRunning
        }

        func release() {
            isReleased = true
            waiter?.resume()
            waiter = nil
        }
    }

    /// The phases in the order their pipelines were made.
    @MainActor
    final class HeldPhases {
        private var phases: [HeldPhase] = []

        func add() -> HeldPhase {
            let phase = HeldPhase()
            phases.append(phase)
            return phase
        }

        func at(_ index: Int) -> HeldPhase? {
            phases.indices.contains(index) ? phases[index] : nil
        }

        func releaseAll() {
            phases.forEach { $0.release() }
        }
    }

    @MainActor
    struct Setup {
        let coordinator: DeviceDiscoveryCoordinator
        let browser: BonjourDiscoveryService
        let phases: HeldPhases
        let otherNetwork: NetworkProfile
        let container: ModelContainer

        /// Ends the scan before the test's store is freed (#673).
        func finish() async {
            let scan = coordinator.scanTask
            coordinator.stopScan()
            phases.releaseAll()
            await scan?.value
            browser.stopDiscovery()
        }
    }

    /// `firstResults`, if given, holds the first scan's results.
    private func makeSetup(holding firstResults: HeldResults? = nil) throws -> Setup {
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
                    serviceProvider: {
                        await held.noteBrowsing()
                        return []
                    },
                    stopProvider: {
                        await held.holdCleanup()
                        await inputs.bonjourStopProvider()
                        await held.noteCleanedUp(browserRunning: browser.isDiscovering)
                    }
                )
                guard isFirst, let firstResults else {
                    return ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])
                }
                return ScanPipeline(steps: [ScanPipeline.Step(phases: [phase, HoldResultsPhase(results: firstResults)], concurrent: true)])
            },
            portChecker: { _, _, _ in false },
            scanHistory: .forTesting(),
            dispatcher: DeviceEventDispatcher(),
            joinClock: .forTests,
            gatewayIP: { "192.168.1.1" }
        )
        return Setup(coordinator: coordinator, browser: browser, phases: phases, otherNetwork: otherNetwork, container: container)
    }

    /// Starts a scan, replaces it as a network change does, and waits until the replaced scan's task
    /// has ended and the replacement is browsing. The replaced scan's phase is still in its cleanup.
    private func replaceARunningScan(_ setup: Setup) async {
        #expect(setup.coordinator.rescan(.user(setup.otherNetwork)))
        await waitUntil { setup.phases.at(0)?.isBrowsing == true }
        let replaced = setup.coordinator.scanTask
        #expect(setup.coordinator.rescan(.networkChanged))
        await replaced?.value
        await waitUntil { setup.phases.at(0)?.reachedCleanup == true && setup.phases.at(1)?.isBrowsing == true }
        #expect(setup.phases.at(0)?.reachedCleanup == true)
        #expect(setup.phases.at(1)?.isBrowsing == true)
    }

    /// A cancelled scan's task ends by reading its results. Holding them makes it end after the
    /// replacement's browser started; otherwise the order depends on how long starting a scan takes.
    @Test func aReplacedScansLateTaskLeavesTheReplacementsBrowserRunning() async throws {
        let results = HeldResults()
        defer { results.release() }
        let setup = try makeSetup(holding: results)
        #expect(setup.coordinator.rescan(.user(setup.otherNetwork)))
        await waitUntil { setup.phases.at(0)?.isBrowsing == true && results.isHeld }
        let replaced = setup.coordinator.scanTask
        #expect(setup.coordinator.rescan(.networkChanged))
        await waitUntil { setup.phases.at(1)?.isBrowsing == true }
        #expect(setup.browser.isDiscovering)

        results.release()
        await replaced?.value
        #expect(!results.timedOut, "the replaced scan ended after the replacement started browsing")
        #expect(setup.browser.isDiscovering)
        await setup.finish()
    }

    @Test func aReplacedScansLatePhaseLeavesTheReplacementsBrowserRunning() async throws {
        let setup = try makeSetup()
        await replaceARunningScan(setup)

        setup.phases.at(0)?.release()
        await waitUntil { setup.phases.at(0)?.browserRunningAfterCleanup != nil }
        #expect(setup.phases.at(0)?.browserRunningAfterCleanup == true)

        // The replacement's own cleanup still stops it.
        setup.phases.at(1)?.release()
        await waitUntil { setup.phases.at(1)?.browserRunningAfterCleanup != nil }
        #expect(setup.phases.at(1)?.browserRunningAfterCleanup == false)
        await setup.finish()
    }

    /// With no new scan, cancelling still stops the browser: at once from `stopScan()`, and from the
    /// scan's own cleanup when only its task is cancelled. The phase's cleanup is held throughout.
    @Test(arguments: [true, false])
    func aCancelledScanWithNoReplacementStopsItsBrowser(usingStopScan: Bool) async throws {
        let setup = try makeSetup()
        #expect(setup.coordinator.rescan(.user(setup.otherNetwork)))
        await waitUntil { setup.phases.at(0)?.isBrowsing == true }
        #expect(setup.browser.isDiscovering)
        if usingStopScan {
            setup.coordinator.stopScan()
        } else {
            let scan = setup.coordinator.scanTask
            scan?.cancel()
            await scan?.value
        }
        #expect(!setup.browser.isDiscovering)
        #expect(setup.phases.at(0)?.browserRunningAfterCleanup == nil, "the phase hadn't cleaned up yet")
        await setup.finish()
    }

    @Test func anEndedProbesLatePhaseLeavesTheNextScansBrowserRunning() async throws {
        let setup = try makeSetup()
        let probe = Task { await setup.coordinator.identificationProbe(legacy: UUID()) }
        await waitUntil { setup.phases.at(0)?.isBrowsing == true }
        #expect(!setup.coordinator.rescan(.user(setup.otherNetwork)), "the scan waits for the probe")
        probe.cancel()
        #expect(await probe.value == nil)
        await waitUntil { setup.phases.at(1)?.isBrowsing == true }
        #expect(setup.phases.at(1)?.isBrowsing == true, "the queued scan runs once the probe ends")

        setup.phases.at(0)?.release()
        await waitUntil { setup.phases.at(0)?.browserRunningAfterCleanup != nil }
        #expect(setup.phases.at(0)?.browserRunningAfterCleanup == true)
        await setup.finish()
    }

    @Test func stoppingScansLeavesAProbesBrowserRunning() async throws {
        let setup = try makeSetup()
        let probe = Task { await setup.coordinator.identificationProbe(legacy: UUID()) }
        await waitUntil { setup.phases.at(0)?.isBrowsing == true }
        setup.coordinator.stopScan()
        #expect(setup.browser.isDiscovering)
        probe.cancel()
        _ = await probe.value
        #expect(!setup.browser.isDiscovering, "the probe stops its own browse")
        await setup.finish()
    }

    @Test func anEndedProbeLeavesANewerBrowseRunning() async throws {
        let setup = try makeSetup()
        let probe = Task { await setup.coordinator.identificationProbe(legacy: UUID()) }
        await waitUntil { setup.phases.at(0)?.isBrowsing == true }
        setup.browser.startDiscovery()
        probe.cancel()
        _ = await probe.value
        #expect(setup.browser.isDiscovering)
        await setup.finish()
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

@MainActor
private func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
}
