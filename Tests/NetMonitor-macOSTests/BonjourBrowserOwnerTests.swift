import Testing
import AppKit
import Foundation
import NetworkScanKit
import SwiftData
import SwiftUI
import Synchronization
@testable import NetMonitor_macOS
@testable import NetMonitorCore

/// #842: scans and identification probes share one Bonjour browser, and each stops only the browse
/// it started. "Still running" is `isDiscovering`: what a real browser finds depends on the network.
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
        private(set) var deliveredGeneration: UInt64?
        /// Whether the shared browser was running right after this phase's cleanup.
        private(set) var browserRunningAfterCleanup: Bool?
        private let cleanup = Gate()
        private let delivery = Gate()

        /// What the phase's browser found: `service` once delivered, if the browser still runs then.
        func services(_ service: BonjourServiceInfo?, from browser: BonjourDiscoveryService) async -> [BonjourServiceInfo] {
            isBrowsing = true
            guard let service else { return [] }
            await delivery.wait()
            guard browser.isDiscovering else { return [] }
            deliveredGeneration = browser.generation
            return [service]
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
        let browser = BonjourDiscoveryService(makeBrowser: { _, _ in NoOpScanBrowser() })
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
            let replacementGeneration = setup.browser.generation
            let replacementPhase = try #require(setup.phases.at(1))

            setup.phases.at(0)?.releaseCleanup()
            try await waitUntil("the old phase cleaned up") { setup.phases.at(0)?.browserRunningAfterCleanup != nil }
            #expect(setup.phases.at(0)?.browserRunningAfterCleanup == true)

            replacementPhase.deliverService()
            try await waitUntil("the browser delivers the fixture") { replacementPhase.deliveredGeneration != nil }
            #expect(replacementPhase.deliveredGeneration == replacementGeneration, "the replacement browser receives the fixture")
            // The replacement's own cleanup still stops its browser.
            replacementPhase.releaseCleanup()
            try #require(await ends(replacement), "the replacement ends")
            #expect(replacementPhase.browserRunningAfterCleanup == false)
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

extension BonjourBrowserOwnerTests {
    @Test func openingAndFinishingProDetailLeavesTheScanBrowsing() async throws {
        try await withSetup { setup in
            let coordinator = setup.coordinator
            try #require(coordinator.rescan(.user(setup.otherNetwork)))
            _ = try setup.currentScan()
            try await waitUntil("the scan starts browsing") { setup.phases.at(0)?.isBrowsing == true }
            let scanBrowse = setup.browser.generation
            try #require(setup.browser.isDiscovering)

            let row = detailRow(in: setup)
            // Use the real default browser here to verify the page owns it independently.
            // The browser sends only Bonjour (mDNS) queries and opens no connection to a device.
            let window = showDetail(ProDeviceDetailView(device: row), in: setup)
            defer { window.close() }

            try await waitUntil("the Pro detail's Bonjour lookup completed and saved its labels", timeout: stallTolerance) {
                row.discoveredServices?.filter { $0 == "Alpha" || $0 == "Zulu" } == ["Alpha", "Zulu"]
            }
            #expect(setup.browser.generation == scanBrowse, "opening Pro Detail must not replace the scan's browse")
            #expect(setup.browser.isDiscovering, "finishing Pro Detail must not stop the scan's browse")
        }
    }

    @Test(arguments: [false, true])
    func proDetailStopsItsOwnBrowse(closeEarly: Bool) async throws {
        try await withSetup { setup in
            try #require(setup.coordinator.rescan(.user(setup.otherNetwork)))
            _ = try setup.currentScan()
            try await waitUntil("the scan starts browsing") { setup.phases.at(0)?.isBrowsing == true }
            let scanBrowse = setup.browser.generation
            let row = detailRow(in: setup)
            let detailBrowser = DetailBrowserFixture()
            let window = showDetail(ProDeviceDetailView(device: row, makeBonjourScanner: { detailBrowser }), in: setup)
            defer { window.close() }

            try await waitUntil("the detail starts its own browse", timeout: stallTolerance) { detailBrowser.startedAt != nil }
            let started = try #require(detailBrowser.startedAt)
            try #require(detailBrowser.isDiscovering)
            #expect(setup.browser.isDiscovering)
            #expect(setup.browser.generation == scanBrowse)
            if closeEarly {
                window.contentView = nil
                window.close()
            }

            try await waitUntil("the detail stops its browse", timeout: stallTolerance) { detailBrowser.stoppedAt != nil }
            #expect(!detailBrowser.isDiscovering)
            #expect(detailBrowser.stopCount == 1)
            #expect(setup.browser.isDiscovering)
            #expect(setup.browser.generation == scanBrowse)
            if closeEarly {
                let stopped = try #require(detailBrowser.stoppedAt)
                #expect(stopped - started < .seconds(4), "closing the page stops the browse before its normal four-second window")
            } else {
                #expect(row.discoveredServices == ["Alpha", "Fixture Web (_http._tcp)", "Zulu"])
            }
        }
    }

    @Test func detailDisplaysTheCurrentInterfaceAfterTheOriginalBrowseSaves() async throws {
        try await withSetup { setup in
            let context = setup.coordinator.modelContext
            let original = detailRow(in: setup)
            original.deviceGroupID = UUID()
            original.groupPrimaryID = original.id
            let newer = LocalDevice(ipAddress: "127.0.0.10", macAddress: "", hostname: "other-interface.local")
            newer.deviceGroupID = original.deviceGroupID
            newer.groupPrimaryID = original.id
            newer.lastSeen = original.lastSeen.addingTimeInterval(-60)
            newer.openPorts = [443]
            newer.discoveredServices = ["Other interface label"]
            context.insert(newer)
            try context.save()

            let browser = DetailBrowserFixture()
            let reply = Gate()
            let window = showDetail(ProDeviceDetailView(device: original, makeBonjourScanner: { browser }), in: setup, holding: reply)
            defer {
                reply.open()
                window.close()
            }

            try await waitUntil("the original interface's Bonjour resolve is held") { reply.isWaiting }
            let before = DeviceGroupMembers.projection(of: original, rows: [original, newer])
            #expect(before.current.id == original.id)
            #expect(ProDeviceDetailView.displayedBonjourServices(for: before) == ["Zulu", "Alpha"])

            newer.lastSeen = original.lastSeen.addingTimeInterval(1)
            try context.save()
            reply.open()
            try await waitUntil("the original browse stopped after saving") { browser.stopCount == 1 }

            let reader = ModelContext(setup.container)
            let savedOriginal = try #require(reader.model(for: original.persistentModelID) as? LocalDevice)
            let savedNewer = try #require(reader.model(for: newer.persistentModelID) as? LocalDevice)
            #expect(savedOriginal.discoveredServices == ["Alpha", "Fixture Web (_http._tcp)", "Zulu"])
            let after = DeviceGroupMembers.projection(of: savedOriginal, rows: [savedOriginal, savedNewer])
            #expect(after.primary.id == original.id)
            #expect(after.current.id == newer.id)
            #expect(after.current.openPorts == [443])
            #expect(ProDeviceDetailView.displayedBonjourServices(for: after) == ["Other interface label"])
        }
    }

    @Test(arguments: [true, false])
    func lateBonjourReplyRespectsNewerAddressOwners(otherIsNewer: Bool) async throws {
        try await withSetup { setup in
            let context = setup.coordinator.modelContext
            let original = detailRow(in: setup)
            original.networkProfileID = setup.otherNetwork.id
            original.lastSeen = Date().addingTimeInterval(-60)
            try context.save()

            let reply = Gate()
            let browser = DetailBrowserFixture()
            let window = showDetail(ProDeviceDetailView(device: original, makeBonjourScanner: { browser }), in: setup, holding: reply)
            defer {
                reply.open()
                window.contentView = nil
                window.close()
            }

            try await waitUntil("the original row's Bonjour reply is held") { reply.isWaiting }
            let other = LocalDevice(
                ipAddress: original.ipAddress, macAddress: "02:00:00:00:00:02",
                hostname: "scan-host.local", networkProfileID: original.networkProfileID
            )
            other.lastSeen = original.lastSeen.addingTimeInterval(otherIsNewer ? 1 : -1)
            other.discoveredServices = ["Scan label"]
            context.insert(other)
            try context.save()

            reply.open()
            try await waitUntil("the page's browse stopped after the reply") { browser.stopCount == 1 }

            let reader = ModelContext(setup.container)
            let savedOriginal = try #require(reader.model(for: original.persistentModelID) as? LocalDevice)
            let savedOther = try #require(reader.model(for: other.persistentModelID) as? LocalDevice)
            let expectedLabels = otherIsNewer ? ["Zulu", "Alpha"] : ["Alpha", "Fixture Web (_http._tcp)", "Zulu"]
            #expect(savedOriginal.discoveredServices == expectedLabels)
            #expect(savedOther.discoveredServices == ["Scan label"])
            let displayed = DeviceGroupMembers.projection(of: original, rows: [original])
            #expect(ProDeviceDetailView.displayedBonjourServices(for: displayed) == expectedLabels)
        }
    }

    enum DetailBrowseCase: CaseIterable {
        case recentlySeen, lastSeenSixteenMinutesAgo, heldBrowserStart, closesWhileStarting, listUpdatedDuringBrowse
        case offline, cached, closesWhileOnline, closesWhileOffline, closesWhileCached

        var status: DeviceStatus {
            switch self {
            case .offline, .closesWhileOffline: .offline
            case .cached, .closesWhileCached: .cached
            default: .online
            }
        }

        var closesEarly: Bool { [.closesWhileOnline, .closesWhileOffline, .closesWhileCached, .closesWhileStarting].contains(self) }
    }

    @Test(arguments: DetailBrowseCase.allCases)
    func detailLabelsOnlyTheOpenOnlineRow(scenario: DetailBrowseCase) async throws {
        try await withSetup { setup in
            let row = detailRow(in: setup)
            let minutesAgo = scenario == .lastSeenSixteenMinutesAgo ? 16 : 1
            row.lastSeen = Date().addingTimeInterval(-60 * Double(minutesAgo))
            let other = LocalDevice(ipAddress: "127.0.0.10", macAddress: "", hostname: "fixture.local")
            other.discoveredServices = ["Other saved label"]
            setup.coordinator.modelContext.insert(other)
            let browser = DetailBrowserFixture(services: [
                BonjourService(name: "Fixture Web", type: "_http._tcp"),
                BonjourService(name: "Unrelated", type: "_ssh._tcp", hostName: "fixture.local", addresses: ["127.0.0.10"])
            ], holdStart: [.heldBrowserStart, .closesWhileStarting].contains(scenario))
            let reply = scenario == .listUpdatedDuringBrowse ? Gate() : nil
            let window = showDetail(ProDeviceDetailView(device: row, makeBonjourScanner: { browser }), in: setup, holding: reply)
            defer {
                reply?.open()
                browser.finishStarting()
                window.close()
            }

            try await waitUntil("the detail requests a browse") { browser.startedAt != nil }
            row.status = scenario.status
            if scenario == .heldBrowserStart {
                let requested = try #require(browser.startedAt)
                // Hold past the entire production lookup window, then publish the first replies.
                try await ContinuousClock().sleep(until: requested + .seconds(5))
                #expect(browser.stopCount == 0, "the lookup window must not expire while the browser is starting")
                browser.finishStarting()
            }
            if scenario == .closesWhileStarting {
                try await waitUntil("the page is waiting for browser start") { browser.isWaitingForStart }
            }
            if let reply {
                try await waitUntil("the page is waiting for a Bonjour resolution") { reply.isWaiting }
            }
            let refreshedDuringBrowse = scenario == .closesWhileStarting
                ? ["Zulu refreshed label", "Alpha refreshed label"] : ["Refreshed during browse"]
            if scenario.closesEarly || scenario == .listUpdatedDuringBrowse {
                row.discoveredServices = refreshedDuringBrowse
                try setup.coordinator.modelContext.save()
            }
            if scenario.closesEarly {
                window.contentView = nil
                window.close()
            }
            reply?.open()
            try await waitUntil("the detail stops browsing") { browser.stopCount == 1 }
            #expect(!browser.isDiscovering)

            switch scenario {
            case .closesWhileOnline, .closesWhileOffline, .closesWhileCached:
                #expect(row.discoveredServices == refreshedDuringBrowse)
            case .closesWhileStarting:
                let reader = ModelContext(setup.container)
                let saved = try #require(reader.model(for: row.persistentModelID) as? LocalDevice)
                #expect(saved.discoveredServices == refreshedDuringBrowse)
            case .recentlySeen, .heldBrowserStart:
                #expect(row.discoveredServices == ["Alpha", "Fixture Web (_http._tcp)", "Zulu"])
            case .listUpdatedDuringBrowse:
                let reader = ModelContext(setup.container)
                let saved = try #require(reader.model(for: row.persistentModelID) as? LocalDevice)
                #expect(saved.discoveredServices == ["Fixture Web (_http._tcp)", "Refreshed during browse"])
            case .offline, .cached, .lastSeenSixteenMinutesAgo:
                #expect(row.discoveredServices == ["Zulu", "Alpha"])
            }
            #expect(other.discoveredServices == ["Other saved label"])
            #expect(row.status == scenario.status)
        }
    }

    private func detailRow(in setup: Setup) -> LocalDevice {
        let row = LocalDevice(ipAddress: "127.0.0.1", macAddress: "", hostname: "fixture.local", vendor: "Fixture")
        row.openPorts = [80]
        // The real enrichment sorts these labels before saving, even without any LAN replies.
        row.discoveredServices = ["Zulu", "Alpha"]
        setup.coordinator.modelContext.insert(row)
        return row
    }

    private func showDetail(_ detail: ProDeviceDetailView, in setup: Setup, holding reply: Gate? = nil) -> NSWindow {
        var detail = detail
        detail.measureLatency = { _ in
            ShellPingResult(transmitted: 5, received: 0, packetLoss: 100, minLatency: 0, avgLatency: 0, maxLatency: 0, stddevLatency: 0)
        }
        detail.lookupMaker = { _ in nil }
        detail.lookupHostname = { _ in nil }
        detail.bonjourLookup.ipv4Addresses = { service in
            guard service.name == "Fixture Web" else { return service.addresses }
            await reply?.wait()
            return ["127.0.0.1"]
        }
        HostedPageStores.keep(setup.container)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: detail.environment(setup.coordinator).modelContainer(setup.container))
        window.orderBack(nil)
        return window
    }
}

@MainActor
private final class DetailBrowserFixture: BonjourDiscoveryServiceProtocol {
    let isBrowseUsable = true
    let discoveredServices: [BonjourService]
    private let startGate: BonjourBrowserOwnerTests.Gate?

    init(
        services: [BonjourService] = [
            BonjourService(name: "Fixture Web", type: "_http._tcp", addresses: ["127.0.0.1"]),
            BonjourService(name: "Other service", type: "_ssh._tcp", hostName: "different.local")
        ],
        holdStart: Bool = false
    ) {
        discoveredServices = services
        startGate = holdStart ? BonjourBrowserOwnerTests.Gate() : nil
    }

    private(set) var isDiscovering = false
    private(set) var startedAt: ContinuousClock.Instant?
    private(set) var stoppedAt: ContinuousClock.Instant?
    private(set) var stopCount = 0
    private(set) var isWaitingForStart = false
    private var continuation: AsyncStream<BonjourService>.Continuation?

    func discoveryStream(serviceType: String?) -> AsyncStream<BonjourService> {
        #expect(serviceType == nil, "the detail browses its usual types")
        startedAt = .now
        isDiscovering = true
        let (stream, continuation) = AsyncStream.makeStream(of: BonjourService.self)
        self.continuation = continuation
        if startGate == nil { yieldServices() }
        return stream
    }

    func browsersStarted() async -> Bool {
        guard let startGate else { return isDiscovering }
        isWaitingForStart = true
        await withTaskCancellationHandler {
            await startGate.wait()
        } onCancel: {
            Task { @MainActor in startGate.open() }
        }
        isWaitingForStart = false
        return isDiscovering && !Task.isCancelled
    }

    func finishStarting() {
        guard let startGate else { return }
        startGate.open()
        yieldServices()
    }

    private func yieldServices() {
        for service in discoveredServices {
            continuation?.yield(service)
        }
    }

    func stopDiscovery() {
        stopCount += 1
        stoppedAt = .now
        isDiscovering = false
        continuation?.finish()
        continuation = nil
    }

    func startDiscovery(serviceType: String?) {
        Issue.record("The page should use the discovery stream")
    }

    func resolveService(_ service: BonjourService) async -> BonjourService? { nil }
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

/// Lets the main actor run what a scan's end put on it: starting a queued scan.
@MainActor
private func letQueuedScansStart() async {
    for _ in 0 ..< 20 {
        await Task.yield()
    }
}

/// Fails the test, naming `what` it waited for, when `condition` isn't met in time.
@MainActor
private func waitUntil(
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
