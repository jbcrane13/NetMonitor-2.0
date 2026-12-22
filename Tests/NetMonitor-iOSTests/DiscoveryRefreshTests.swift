import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftUI
import Testing
@testable import NetMonitor_iOS

/// A discovery whose scan runs until the test ends it, and, as the real one, ignores a scan asked
/// for while one runs. Nothing touches the network.
@MainActor
@Observable
final class GatedDiscoveryService: DeviceDiscoveryServiceProtocol {
    var discoveredDevices: [DiscoveredDevice] = []
    var isScanning: Bool {
        isScanningReads += 1
        if let limit = runawayReadLimit, isScanningReads > limit {
            runawayReadLimit = nil
            scanning = false
        }
        return scanning
    }

    private var scanning = false
    /// How often `isScanning` was read.
    @ObservationIgnored private(set) var isScanningReads = 0
    /// After this many reads `isScanning` turns false, so a caller that spins on it ends.
    @ObservationIgnored var runawayReadLimit: Int?
    var scanProgress: Double = 0
    var scanPhase: ScanDisplayPhase = .idle
    var lastScanDate: Date?
    var lastScanIsCurrent = true
    /// Set to have every finished scan read as retracted since (`scanIsCurrent`).
    var scansAreStale = false

    func scanIsCurrent(_ scan: FinishedScan) -> Bool {
        !scansAreStale
    }

    private(set) var droppedScanCount = 0
    /// The network of every scan that started, in order.
    private(set) var scans: [NetworkProfile?] = []
    /// The date a scan that runs to the end is stamped with.
    var clock: () -> Date = Date.init
    /// Called with the network of a scan that was dropped.
    var onDropped: ((NetworkProfile?) -> Void)?
    /// What a scan of a network finds, by the network's ID.
    var results: [UUID: [DiscoveredDevice]] = [:]
    private var cache: [UUID: [DiscoveredDevice]] = [:]
    /// The token of the last scan that ran to the end: it names that scan's network.
    private(set) var completedScanToken: JoinToken?
    private var gate: CheckedContinuation<ScanEnd, Never>?

    private enum ScanEnd {
        case completed, dropped, stopped
    }

    func scanNetwork(subnet: String?) async {
        _ = await scan(profile: nil)
    }

    func scanNetwork(profile: NetworkProfile?) async {
        _ = await scan(profile: profile)
    }

    /// What became of this scan, as the real discovery says it: its own date and devices.
    func scan(profile: NetworkProfile?) async -> ScanOutcome {
        guard !isScanning else { return .notStarted }
        scanning = true
        scans.append(profile)
        let end = await withCheckedContinuation { gate = $0 }
        defer { scanning = false }
        switch end {
        case .completed:
            let date = clock()
            lastScanDate = date
            let token = JoinToken(generation: 0, networkID: profile?.id)
            completedScanToken = token
            let found = profile.flatMap { results[$0.id] }
            if let profile, let found {
                discoveredDevices = found
                cache[profile.id] = found
            }
            guard lastScanIsCurrent else { return .stopped }
            return .finished(FinishedScan(date: date, token: token, devices: found ?? []))
        case .dropped:
            droppedScanCount += 1
            onDropped?(profile)
            return .dropped
        case .stopped:
            return .stopped
        }
    }

    /// Ends the running scan: it ran to the end, or was dropped as one whose path changed (#628).
    func endScan(dropped: Bool = false) {
        let running = gate
        gate = nil
        running?.resume(returning: dropped ? .dropped : .completed)
    }

    func cachedDevices(for profile: NetworkProfile?) -> [DiscoveredDevice] {
        profile.flatMap { cache[$0.id] } ?? discoveredDevices
    }

    /// Ends the running scan as stopped: nothing is published and nothing is dropped.
    func stopScan() {
        let running = gate
        gate = nil
        running?.resume(returning: .stopped)
    }
}

/// #718: when the iPhone refreshes device discovery by itself.
@Suite("Discovery refresh")
@MainActor
struct DiscoveryRefreshTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private let discovery = GatedDiscoveryService()

    private func makeRefresh(network: NetworkProfile? = nil, willScan: @escaping @MainActor () -> Void = {}) -> DiscoveryRefresh {
        discovery.clock = { Self.now }
        return DiscoveryRefresh(discovery: discovery, network: { network }, now: { Self.now }, willScan: willScan)
    }

    /// Makes the request and ends the one scan it may start; returns how many scans started.
    private func scansStarted(by trigger: DiscoveryRefresh.Trigger, in refresh: DiscoveryRefresh) async -> Int {
        let before = discovery.scans.count
        let request = Task { await refresh.request(trigger) }
        await waitUntil({ discovery.isScanning }, timeout: .milliseconds(300))
        discovery.endScan()
        await request.value
        return discovery.scans.count - before
    }

    // MARK: - Which trigger scans

    @Test func aColdLaunchScansWhateverTheLastScansAge() async {
        discovery.lastScanDate = Self.now
        #expect(await scansStarted(by: .launch, in: makeRefresh()) == 1)
    }

    @Test func everyForegroundReturnScansWhateverTheLastScansAge() async {
        let refresh = makeRefresh()
        discovery.lastScanDate = Self.now
        #expect(await scansStarted(by: .foregroundReturn, in: refresh) == 1)
        #expect(await scansStarted(by: .foregroundReturn, in: refresh) == 1, "the scan a moment ago does not excuse this return")
    }

    @Test func enteringTheMapScansWhenNoScanHasCompleted() async {
        // Devices from an earlier launch are on screen, but nothing was scanned this launch.
        discovery.discoveredDevices = [DiscoveredDevice(ipAddress: "192.168.1.50", latency: 5, discoveredAt: Self.now)]
        #expect(await scansStarted(by: .mapEntry, in: makeRefresh()) == 1)
    }

    @Test func enteringTheMapJustUnderFiveMinutesAfterAScanDoesNotScan() async {
        discovery.lastScanDate = Self.now.addingTimeInterval(-299.999)
        #expect(await scansStarted(by: .mapEntry, in: makeRefresh()) == 0)
    }

    @Test func enteringTheMapExactlyFiveMinutesAfterAScanScans() async {
        discovery.lastScanDate = Self.now.addingTimeInterval(-300)
        #expect(await scansStarted(by: .mapEntry, in: makeRefresh()) == 1)
    }

    @Test func aScanOfANetworkThePhoneLeftIsNotASuccessfulScan() async {
        discovery.lastScanDate = Self.now
        discovery.lastScanIsCurrent = false
        #expect(await scansStarted(by: .mapEntry, in: makeRefresh()) == 1)
    }

    @Test func theScanIsOfTheNetworkThePhoneIsOn() async {
        let home = NetworkProfile(
            id: UUID(), interfaceName: "en0", ipAddress: "10.9.0.7",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0x0A09_0000, broadcastAddress: 0x0A09_00FF, interfaceAddress: 0x0A09_0007, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi, name: "Home", gatewayIP: "10.9.0.1", subnet: "10.9.0.0/24", isLocal: true, discoveryMethod: .auto
        )
        _ = await scansStarted(by: .launch, in: makeRefresh(network: home))
        #expect(discovery.scans.map { $0?.id } == [home.id])
    }

    // MARK: - Whether a return may scan

    @Test func aReturnScansOnceOnboardedWithAStore() {
        #expect(DiscoveryRefresh.automaticScanAllowed(uiTesting: false, uiTestOptIn: false, storeDegraded: false, onboarded: true))
    }

    @Test func aReturnDoesNotScanBeforeOnboardingOrWithoutAStore() {
        #expect(!DiscoveryRefresh.automaticScanAllowed(uiTesting: false, uiTestOptIn: false, storeDegraded: false, onboarded: false))
        #expect(!DiscoveryRefresh.automaticScanAllowed(uiTesting: false, uiTestOptIn: false, storeDegraded: true, onboarded: true))
    }

    @Test func aReturnUnderAUITestScansOnlyWhenTheTestAsksForIt() {
        #expect(!DiscoveryRefresh.automaticScanAllowed(uiTesting: true, uiTestOptIn: false, storeDegraded: false, onboarded: true))
        // UI tests never go through onboarding, so its flag is not asked for.
        #expect(DiscoveryRefresh.automaticScanAllowed(uiTesting: true, uiTestOptIn: true, storeDegraded: false, onboarded: false))
        #expect(!DiscoveryRefresh.automaticScanAllowed(uiTesting: true, uiTestOptIn: true, storeDegraded: true, onboarded: false))
    }

    @Test func theUITestOptInIsOffOutsideAUITest() {
        // Production never reads it as on: no launch environment asks for it here.
        #expect(!UITestBootstrap.scansOnForegroundReturn)
        #expect(!UITestBootstrap.scansAtLaunch)
        #expect(!DiscoveryRefresh.automaticScanAllowed(uiTesting: false, uiTestOptIn: true, storeDegraded: false, onboarded: false))
    }

    // MARK: - Before automatic scans are allowed

    @MainActor
    private final class Count {
        var value = 0
    }

    /// A return from the background as the app wires it: the network check reports the change to
    /// the refresh, as the network-change monitor's callback does.
    private func returnFromBackground(ontoAnotherNetwork changed: Bool, refresh: DiscoveryRefresh, rescans: Count = Count()) async -> UInt64 {
        let clock = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        let handler = ForegroundReturn(joinClock: clock)
        var work: [Task<Void, Never>] = []
        var previous = ScenePhase.active
        for phase in [ScenePhase.inactive, .background, .inactive, .active] {
            handler.sceneChanged(
                from: previous,
                to: phase,
                networkChanged: {
                    if changed {
                        work.append(Task { await refresh.networkChanged(to: nil) })
                    }
                    return changed
                },
                refresh: { work.append(Task { await refresh.request(.foregroundReturn) }) }
            )
            previous = phase
        }
        await waitUntil({ discovery.isScanning || rescans.value > 0 }, timeout: .milliseconds(200))
        discovery.endScan()
        for task in work {
            await task.value
        }
        return clock.generation.value
    }

    @Test func aReturnOntoAnotherNetworkBeforeOnboardingStartsNoScan() async {
        let rescans = Count()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil }, now: { Self.now }, rescan: { _ in rescans.value += 1 })
        refresh.allowsAutomaticScan = { _ in false }

        let resumes = await returnFromBackground(ontoAnotherNetwork: true, refresh: refresh, rescans: rescans)

        #expect(rescans.value == 0, "the scan would raise the local network prompt before onboarding asks for it")
        #expect(discovery.scans.isEmpty)
        #expect(resumes == 1, "the return still counts as a join")
    }

    @Test func aReturnOntoTheSameNetworkBeforeOnboardingStartsNoScan() async {
        let refresh = makeRefresh()
        refresh.allowsAutomaticScan = { _ in false }

        let resumes = await returnFromBackground(ontoAnotherNetwork: false, refresh: refresh)

        #expect(discovery.scans.isEmpty)
        #expect(resumes == 1)
    }

    @Test func aReturnOntoAnotherNetworkOnceOnboardedScansIt() async {
        let rescans = Count()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil }, now: { Self.now }, rescan: { _ in rescans.value += 1 })
        refresh.allowsAutomaticScan = { $0 == .networkChange }

        _ = await returnFromBackground(ontoAnotherNetwork: true, refresh: refresh, rescans: rescans)

        #expect(rescans.value == 1)
        #expect(discovery.scans.isEmpty, "the network change's scan is the return's scan")
    }

    @Test func aLaunchBeforeAutomaticScansAreAllowedStartsNoScanButTheMapStillScans() async {
        let refresh = makeRefresh()
        refresh.allowsAutomaticScan = { _ in false }
        #expect(await scansStarted(by: .launch, in: refresh) == 0)
        #expect(await scansStarted(by: .mapEntry, in: refresh) == 1, "opening the Map is the user's own move")
    }

    // MARK: - A scan someone asked for

    private static let branch = NetworkProfile(
        id: UUID(), interfaceName: "en0", ipAddress: "172.16.1.7",
        network: NetworkUtilities.IPv4Network(
            networkAddress: 0xAC10_0100, broadcastAddress: 0xAC10_01FF, interfaceAddress: 0xAC10_0107, netmask: 0xFFFF_FF00
        ),
        connectionType: .wifi, name: "Branch", gatewayIP: "172.16.1.1", subnet: "172.16.1.0/24", isLocal: false, discoveryMethod: .manual
    )

    /// Such as leaving the Map, which cancels its entry, while a picked network waits behind a scan
    /// from the Dashboard.
    @Test func aCancelledScanRequestStopsWaitingAndStartsNoScan() async {
        let refresh = makeRefresh()
        let running = Task { await discovery.scanNetwork(profile: nil) }
        await waitUntil { discovery.isScanning }
        let returned = Count()
        let picked = Task {
            await refresh.scan(Self.branch)
            returned.value += 1
        }
        // Lets the request reach its wait.
        await waitUntil({ returned.value == 1 }, timeout: .milliseconds(50))
        #expect(returned.value == 0)

        // A wait that spins on the main actor would never end: the limit ends it, so a failing run ends too.
        discovery.runawayReadLimit = discovery.isScanningReads + 10000
        let readsBefore = discovery.isScanningReads
        picked.cancel()
        await waitUntil({ returned.value == 1 }, timeout: .milliseconds(500))
        let reads = discovery.isScanningReads - readsBefore
        #expect(returned.value == 1, "a cancelled request stops waiting")
        #expect(reads < 10, "and does not spin on the main actor")
        #expect(discovery.scans.count == 1, "nor start its scan")
        #expect(discovery.isScanning, "the running scan goes on")

        discovery.endScan()
        await running.value
        #expect(!discovery.isScanning)
        #expect(discovery.lastScanDate != nil)
        #expect(discovery.scans.count == 1)
        // Ends a scan the cancelled request started, so a failing run ends too.
        discovery.endScan()
        await picked.value
    }

    @Test func aScanAskedForDuringARunningScanWaitsItsTurnAndIsOfItsOwnNetwork() async {
        let branch = Self.branch
        let refresh = makeRefresh()
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        // Such as the Map restoring a picked network with nothing listed while the launch scan runs.
        let picked = Task { await refresh.scan(branch) }
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(100))
        #expect(discovery.scans.count == 1)

        discovery.endScan()
        await launch.value
        await waitUntil { discovery.scans.count == 2 && discovery.isScanning }
        discovery.endScan()
        await picked.value
        #expect(discovery.scans.map { $0?.id } == [nil, branch.id], "the service ignores a scan asked for while one runs; this one is not lost")
    }

    // MARK: - Overlapping triggers

    @Test func aLaunchAndAMapEntryAtOnceAreOneScan() async {
        let refresh = makeRefresh()
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        var mapEntered = false
        let map = Task {
            await refresh.request(.mapEntry)
            mapEntered = true
        }
        await waitUntil({ mapEntered }, timeout: .milliseconds(100))
        #expect(!mapEntered, "the Map waits for the scan it joined")

        discovery.endScan()
        await launch.value
        await map.value
        #expect(discovery.scans.count == 1)
    }

    @Test func returnsDuringARunningScanGetExactlyOneScanAfterIt() async {
        let refresh = makeRefresh()
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        // The app left and came back, twice, and the Map was opened, while the launch scan ran. A
        // resume drops that scan (#628), so the returns still need one.
        let returns = [
            Task { await refresh.request(.foregroundReturn) },
            Task { await refresh.request(.foregroundReturn) },
            Task { await refresh.request(.mapEntry) }
        ]
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(100))
        #expect(discovery.scans.count == 1, "nothing starts while the scan runs")

        discovery.endScan(dropped: true)
        await waitUntil { discovery.scans.count == 2 && discovery.isScanning }
        discovery.endScan()
        await launch.value
        for task in returns {
            await task.value
        }
        #expect(discovery.scans.count == 2)
        #expect(!discovery.isScanning)
    }

    @Test func aReturnDuringSomeoneElsesDroppedScanStillScans() async {
        let refresh = makeRefresh()
        // A scan the refresh didn't start, such as the Map's scan button, running since before the return.
        let other = Task { await discovery.scanNetwork(profile: nil) }
        await waitUntil { discovery.isScanning }
        let returned = Task { await refresh.request(.foregroundReturn) }
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(100))
        #expect(discovery.scans.count == 1)

        discovery.endScan(dropped: true)
        await other.value
        await waitUntil { discovery.scans.count == 2 && discovery.isScanning }
        discovery.endScan()
        await returned.value
        #expect(discovery.scans.count == 2, "the service ignores a scan asked for while one runs; the return's is not lost")
    }

    @Test func aReturnDuringSomeoneElsesScanThatCompletesIsRefreshedByIt() async {
        let refresh = makeRefresh()
        // Such as the scan of the network the phone just joined, started on the same return.
        let other = Task { await discovery.scanNetwork(profile: nil) }
        await waitUntil { discovery.isScanning }
        let returned = Task { await refresh.request(.foregroundReturn) }
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(100))

        discovery.endScan()
        await other.value
        await returned.value
        #expect(discovery.scans.count == 1)
    }

    @Test func theScanAfterADroppedOneReplacesScanRecoverysReplacement() async {
        let (quiet, endQuiet) = AsyncStream<Void>.makeStream()
        let recovery = ScanRecovery(
            generation: JoinGeneration(),
            quietSleep: { _ in
                for await _ in quiet { return }
            },
            isActive: { true }
        )
        var replacements = 0
        recovery.rescan = { _ in replacements += 1 }
        discovery.onDropped = { _ in recovery.scanDropped(nil) }
        let refresh = makeRefresh(willScan: { recovery.scanSuperseded() })

        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        let returned = Task { await refresh.request(.foregroundReturn) }
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(100))
        discovery.endScan(dropped: true)
        await waitUntil { discovery.scans.count == 2 && discovery.isScanning }
        discovery.endScan()
        await launch.value
        await returned.value

        endQuiet.yield()
        await waitUntil({ replacements > 0 }, timeout: .milliseconds(200))
        #expect(replacements == 0, "one scan after the dropped one, not two")
        #expect(discovery.scans.count == 2)
    }
}

// MARK: - A manual network's dropped scan and a return (#628)

extension DiscoveryRefreshTests {
    /// The quiet period before a replacement: over when the test says so.
    private final class Quiet: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var started = 0

        /// How many quiet periods have started.
        var periods: Int {
            lock.withLock { started }
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    started += 1
                    waiting.append(continuation)
                }
            }
        }

        func end() {
            let ended = lock.withLock {
                defer { waiting = [] }
                return waiting
            }
            ended.forEach { $0.resume() }
        }
    }

    /// A scan of the picked manual network is running when the app comes back from the background:
    /// the resume drops it and the return scans the phone's own network. Returns once that scan
    /// runs, with the manual network's replacement waiting out its quiet period.
    private func returnDuringAManualScan(_ recovery: ScanRecovery, _ refresh: DiscoveryRefresh) async -> [Task<Void, Never>] {
        recovery.rescan = { profile in Task { await refresh.replaceDroppedScan(of: profile) } }
        discovery.onDropped = { recovery.scanDropped($0) }
        let manual = Task { _ = await refresh.scan(Self.branch) }
        await waitUntil { discovery.isScanning }
        let returned = Task { await refresh.request(.foregroundReturn) }
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(50))
        discovery.endScan(dropped: true)
        await waitUntil({ discovery.scans.count == 2 && discovery.isScanning }, timeout: .seconds(1))
        return [manual, returned]
    }

    /// Ends every scan and quiet period until `requests` have returned, so a failing run ends too.
    private func end(_ requests: [Task<Void, Never>], _ quiet: Quiet) async {
        let opener = Task {
            while !Task.isCancelled {
                quiet.end()
                discovery.endScan()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        for request in requests {
            await request.value
        }
        opener.cancel()
    }

    @Test(.timeLimit(.minutes(1))) func aReturnDuringAManualNetworksScanStillReplacesThatScan() async {
        let quiet = Quiet()
        let recovery = ScanRecovery(generation: JoinGeneration(), quietSleep: { _ in await quiet.wait() }, isActive: { true })
        let refresh = makeRefresh(willScan: { recovery.scanSuperseded() })
        let requests = await returnDuringAManualScan(recovery, refresh)

        // The quiet period ends while the scan of the phone's network still runs.
        quiet.end()
        await waitUntil({ discovery.scans.count > 2 }, timeout: .milliseconds(100))
        #expect(discovery.scans.count == 2, "the replacement waits its turn")
        discovery.endScan()
        await waitUntil({ discovery.scans.count == 3 }, timeout: .milliseconds(500))
        let scanned = discovery.scans.map { $0?.id }
        await end(requests, quiet)

        #expect(scanned == [Self.branch.id, nil, Self.branch.id], "a scan of the phone's network is not the manual network's replacement")
    }

    @Test(.timeLimit(.minutes(1))) func aSavedScanOfThePhonesNetworkLeavesAManualNetworksReplacementWaiting() async {
        let quiet = Quiet()
        let recovery = ScanRecovery(generation: JoinGeneration(), quietSleep: { _ in await quiet.wait() }, isActive: { true })
        let refresh = makeRefresh(willScan: { recovery.scanSuperseded() })
        let requests = await returnDuringAManualScan(recovery, refresh)

        // The scan of the phone's network ends and is saved before the quiet period is over.
        discovery.endScan()
        await waitUntil { !discovery.isScanning }
        let periods = quiet.periods
        recovery.scanSaved(networks: [UUID()])
        // The replacement that is still owed starts its quiet period again.
        await waitUntil({ quiet.periods > periods }, timeout: .milliseconds(500))
        quiet.end()
        await waitUntil({ discovery.scans.count == 3 }, timeout: .milliseconds(500))
        let scanned = discovery.scans.map { $0?.id }
        await end(requests, quiet)

        #expect(scanned == [Self.branch.id, nil, Self.branch.id])
    }

    @Test(.timeLimit(.minutes(1))) func aSavedScanOfTheManualNetworkEndsItsReplacement() async {
        let quiet = Quiet()
        let recovery = ScanRecovery(generation: JoinGeneration(), quietSleep: { _ in await quiet.wait() }, isActive: { true })
        var replacements = 0
        recovery.rescan = { _ in replacements += 1 }
        recovery.scanDropped(Self.branch)
        // Such as the scan button, tapped during the quiet period.
        recovery.scanSaved(networks: [Self.branch.id])
        quiet.end()
        await waitUntil({ replacements > 0 }, timeout: .milliseconds(200))
        quiet.end()
        #expect(replacements == 0)
    }
}
