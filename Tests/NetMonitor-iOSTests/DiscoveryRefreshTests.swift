import Foundation
import NetMonitorCore
import NetworkScanKit
import Testing
@testable import NetMonitor_iOS

/// A discovery whose scan runs until the test ends it, and, as the real one, ignores a scan asked
/// for while one runs. Nothing touches the network.
@MainActor
@Observable
final class GatedDiscoveryService: DeviceDiscoveryServiceProtocol {
    var discoveredDevices: [DiscoveredDevice] = []
    private(set) var isScanning = false
    var scanProgress: Double = 0
    var scanPhase: ScanDisplayPhase = .idle
    var lastScanDate: Date?
    var lastScanIsCurrent = true
    private(set) var droppedScanCount = 0
    /// The network of every scan that started, in order.
    private(set) var scans: [NetworkProfile?] = []
    /// The date a scan that runs to the end is stamped with.
    var clock: () -> Date = Date.init
    var onDropped: (() -> Void)?
    private var gate: CheckedContinuation<Bool, Never>?

    func scanNetwork(subnet: String?) async {
        await scan(nil)
    }

    func scanNetwork(profile: NetworkProfile?) async {
        await scan(profile)
    }

    private func scan(_ profile: NetworkProfile?) async {
        guard !isScanning else { return }
        isScanning = true
        scans.append(profile)
        let completed = await withCheckedContinuation { gate = $0 }
        if completed {
            lastScanDate = clock()
        } else {
            droppedScanCount += 1
            onDropped?()
        }
        isScanning = false
    }

    /// Ends the running scan: it ran to the end, or was dropped as one whose path changed (#628).
    func endScan(dropped: Bool = false) {
        let running = gate
        gate = nil
        running?.resume(returning: !dropped)
    }

    func cachedDevices(for profile: NetworkProfile?) -> [DiscoveredDevice] {
        discoveredDevices
    }

    func stopScan() {}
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
        #expect(DiscoveryRefresh.returnMayScan(uiTesting: false, uiTestOptIn: false, storeDegraded: false, onboarded: true))
    }

    @Test func aReturnDoesNotScanBeforeOnboardingOrWithoutAStore() {
        #expect(!DiscoveryRefresh.returnMayScan(uiTesting: false, uiTestOptIn: false, storeDegraded: false, onboarded: false))
        #expect(!DiscoveryRefresh.returnMayScan(uiTesting: false, uiTestOptIn: false, storeDegraded: true, onboarded: true))
    }

    @Test func aReturnUnderAUITestScansOnlyWhenTheTestAsksForIt() {
        #expect(!DiscoveryRefresh.returnMayScan(uiTesting: true, uiTestOptIn: false, storeDegraded: false, onboarded: true))
        // UI tests never go through onboarding, so its flag is not asked for.
        #expect(DiscoveryRefresh.returnMayScan(uiTesting: true, uiTestOptIn: true, storeDegraded: false, onboarded: false))
        #expect(!DiscoveryRefresh.returnMayScan(uiTesting: true, uiTestOptIn: true, storeDegraded: true, onboarded: false))
    }

    @Test func theUITestOptInIsOffOutsideAUITest() {
        // Production never reads it as on: no launch environment asks for it here.
        #expect(!UITestBootstrap.scansOnForegroundReturn)
        #expect(!DiscoveryRefresh.returnMayScan(uiTesting: false, uiTestOptIn: true, storeDegraded: false, onboarded: false))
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
        discovery.onDropped = { recovery.scanDropped(nil) }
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
