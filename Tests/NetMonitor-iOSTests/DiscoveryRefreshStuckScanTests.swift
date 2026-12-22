import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import Testing
@testable import NetMonitor_iOS

/// #718, review round 7: a scan stuck where it can't notice a cancel (a command to the Mac) and
/// then ended by a network change must not keep the refresh worker, and with it every later scan,
/// waiting. Runs `DiscoveryRefresh` over the real discovery service, with gated phases and a Mac
/// whose first command never returns until the test lets it.
@Suite("Discovery refresh behind a stuck scan")
@MainActor
struct DiscoveryRefreshStuckScanTests {
    /// Stays shut until the test opens it, whatever happens to the waiting task.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?

        func wait() async {
            await withCheckedContinuation { continuation in
                let open = lock.withLock {
                    if !isOpen { waiter = continuation }
                    return isOpen
                }
                if open { continuation.resume() }
            }
        }

        func finish() {
            let waiting = lock.withLock {
                isOpen = true
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume()
        }
    }

    private struct GatedPhase: ScanPhase, Sendable {
        let id: ScanPhaseID = "stuckScanFixture"
        let displayName = "Fixture"
        let weight: Double = 1.0
        let gate: Gate
        var finds: DiscoveredDevice?

        func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            if let finds {
                await accumulator.upsert(finds)
            }
            await gate.wait()
            await onProgress(1)
        }
    }

    @MainActor
    private final class Scans {
        /// The first host of every pipeline that started, in order.
        var gates: [Gate] = []
    }

    /// Connected until its first command, which does not return until the test lets it.
    private final class SlowMac: MacConnectionServiceProtocol {
        let gate = Gate()
        private(set) var isSending = false
        private var sent = 0
        var connectionState: MacConnectionState { sent >= 1 ? .disconnected : .connected }
        let lastDeviceList: DeviceListPayload? = nil
        let lastDeviceListReceivedAt: Date? = nil
        let macOffersInventory = false
        let linkPath: CompanionLinkPath? = nil
        let connectedMacName: String? = nil
        let isBrowsing = false
        let discoveredMacs: [DiscoveredMac] = []

        func send(command: CommandPayload) async {
            sent += 1
            guard sent == 1 else { return }
            isSending = true
            await gate.wait()
            isSending = false
        }
    }

    private static func network(_ third: UInt32, manual: Bool = false) -> NetworkProfile {
        let base: UInt32 = 0x0A00_0000 | (third << 8)
        return NetworkProfile(
            id: UUID(), interfaceName: "en0", ipAddress: "10.0.\(third).7",
            network: NetworkUtilities.IPv4Network(
                networkAddress: base, broadcastAddress: base | 0xFF, interfaceAddress: base | 0x07, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi, name: "Net \(third)", gatewayIP: "10.0.\(third).1", subnet: "10.0.\(third).0/24",
            isLocal: !manual, discoveryMethod: manual ? .manual : .auto
        )
    }

    /// Opens every phase gate until `work` has returned or the time is up; false when it has not.
    /// With no `scans` the gates stay shut.
    private func finishes(_ scans: Scans?, _ work: Task<Void, Never>, within limit: Duration = .seconds(2)) async -> Bool {
        let done = Done()
        let watcher = Task {
            await work.value
            done.value = true
        }
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !done.value, ContinuousClock.now < deadline {
            scans?.gates.forEach { $0.finish() }
            try? await Task.sleep(for: .milliseconds(2))
        }
        watcher.cancel()
        return done.value
    }

    @MainActor
    private final class Done {
        var value = false
    }

    @Test(.timeLimit(.minutes(1))) func scansGoOnAfterAStuckLaunchScanIsEndedByANetworkChange() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let defaults = try #require(UserDefaults(suiteName: "refresh-stuck-\(UUID().uuidString)"))
        let service = DeviceDiscoveryService(
            macConnectionService: mac, userDefaults: defaults, joinClock: .forTests, stoppedScanGrace: .milliseconds(50),
            surroundings: .isolated
        ) { _, _ in
            let gate = Gate()
            scans.gates.append(gate)
            return ScanPipeline(steps: [ScanPipeline.Step(phases: [GatedPhase(gate: gate)], concurrent: false)])
        }
        let home = Self.network(1), joined = Self.network(2), office = Self.network(9, manual: true)
        let phone = Phone()
        phone.network = home
        let refresh = DiscoveryRefresh(
            discovery: service, network: { phone.network }, rescan: { await service.rescanAfterNetworkChange(profile: $0, scans: $1) }
        )

        // The launch scan is held in its command to the Mac, which never returns.
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { mac.isSending }
        // The phone joins another network: after the wait for the stuck scan, that one is scanned.
        phone.network = joined
        let change = Task { await refresh.networkChanged(to: joined) }
        let joinedScanned = await finishes(scans, change)
        let afterTheChange = service.lastScanDate
        let joinedToken = service.completedScanToken?.networkID

        // With the launch scan's task still stuck: a scan someone asks for, and a return.
        let asked = Asked()
        let picked = Task { asked.scanned = await refresh.scanned(office) }
        let pickedFinished = await finishes(scans, picked)
        let returned = Task { await refresh.request(.foregroundReturn) }
        let returnFinished = await finishes(scans, returned)
        let launchReturned = await finishes(scans, launch, within: .milliseconds(200))
        let pipelines = scans.gates.count
        let beforeRelease = service.lastScanDate
        let tokenBeforeRelease = service.completedScanToken?.networkID

        // The stuck command returns at last.
        mac.gate.finish()
        _ = await finishes(scans, launch)
        _ = await finishes(scans, picked)
        _ = await finishes(scans, returned)

        #expect(joinedScanned)
        #expect(afterTheChange != nil)
        #expect(joinedToken == joined.id)
        #expect(launchReturned, "the refresh worker is let go with its scan")
        #expect(pickedFinished, "a scan asked for afterwards runs")
        #expect(asked.scanned?.network?.id == office.id)
        #expect(asked.scanned?.finished.token?.networkID == office.id, "and reports its own scan")
        #expect(returnFinished, "and so does a return's scan")
        #expect(pipelines == 3, "the network joined, the one asked for, the return: the stuck scan started none")
        #expect(service.lastScanDate == beforeRelease, "the stuck scan, let go at last, changes nothing")
        #expect(service.completedScanToken?.networkID == tokenBeforeRelease)
        #expect(!service.isScanning)
    }

    // MARK: - Leaving a network without joining one to scan

    /// A service whose every scan finds the printer, with one scan of `home` done.
    private func serviceThatScanned(
        _ home: NetworkProfile, _ scans: Scans, joinClock: NetworkJoinClock = .forTests
    ) async throws -> DeviceDiscoveryService {
        let defaults = try #require(UserDefaults(suiteName: "refresh-leaving-\(UUID().uuidString)"))
        let printer = DiscoveredDevice(
            ipAddress: "10.0.1.20", hostname: "Home Printer", vendor: nil, macAddress: nil, latency: 1,
            discoveredAt: Date(), source: .local
        )
        let service = DeviceDiscoveryService(userDefaults: defaults, joinClock: joinClock, surroundings: .isolated) { _, _ in
            let gate = Gate()
            scans.gates.append(gate)
            return ScanPipeline(steps: [ScanPipeline.Step(phases: [GatedPhase(gate: gate, finds: printer)], concurrent: false)])
        }
        #expect(await finishes(scans, Task { await service.scanNetwork(profile: home) }))
        return service
    }

    private static func cellular() -> NetworkProfile {
        NetworkProfile(
            id: UUID(), interfaceName: "pdp_ip0", ipAddress: "10.80.3.7",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0x0A50_0307, broadcastAddress: 0x0A50_0307, interfaceAddress: 0x0A50_0307, netmask: 0xFFFF_FFFF
            ),
            connectionType: .cellular, name: "Cellular", gatewayIP: "10.80.3.7", subnet: "10.80.3.7/32",
            isLocal: true, discoveryMethod: .auto
        )
    }

    /// Without a new scan the old network's still ends and its devices still go: on a switch to
    /// cellular, and on joining another Wi-Fi while automatic scans are not allowed.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func leavingANetworkMidScanEndsItsScanAndClearsItsDevices(forCellular: Bool) async throws {
        let scans = Scans()
        let home = Self.network(1)
        let service = try await serviceThatScanned(home, scans)
        let phone = Phone()
        phone.network = home
        let refresh = DiscoveryRefresh(
            discovery: service, network: { phone.network }, detectsSubnet: { false },
            rescan: { await service.rescanAfterNetworkChange(profile: $0, scans: $1) }
        )
        refresh.allowsAutomaticScan = { _ in forCellular }
        let lastScan = service.lastScanDate
        let running = Task { await service.scanNetwork(profile: home) }
        await waitUntil { scans.gates.count == 2 }
        #expect(service.isScanning)
        #expect(service.discoveredDevices.map(\.ipAddress) == ["10.0.1.20"])

        let joined = forCellular ? Self.cellular() : Self.network(2)
        phone.network = joined
        let change = Task { await refresh.networkChanged(to: joined) }
        #expect(await finishes(nil, change), "nothing to wait for: no scan was started")

        #expect(!service.isScanning, "the old network's scan has ended")
        #expect(service.discoveredDevices.isEmpty, "and its devices are gone")
        #expect(scans.gates.count == 2, "with no scan in its place")
        #expect(await finishes(scans, running))
        #expect(await finishes(scans, change))
        #expect(service.discoveredDevices.isEmpty, "the ended scan publishes nothing")
        #expect(service.lastScanDate == lastScan)
    }

    @Test(.timeLimit(.minutes(1))) func leavingWiFiForCellularClearsAFinishedScansDevices() async throws {
        let scans = Scans()
        let home = Self.network(1)
        let service = try await serviceThatScanned(home, scans)
        let phone = Phone()
        phone.network = home
        let refresh = DiscoveryRefresh(
            discovery: service, network: { phone.network }, detectsSubnet: { false },
            rescan: { await service.rescanAfterNetworkChange(profile: $0, scans: $1) }
        )
        #expect(service.discoveredDevices.map(\.ipAddress) == ["10.0.1.20"])

        phone.network = Self.cellular()
        let change = Task { await refresh.networkChanged(to: phone.network) }
        #expect(await finishes(nil, change), "nothing to wait for: no scan was started")
        #expect(service.discoveredDevices.isEmpty)
        #expect(scans.gates.count == 1, "no scan of the cellular interface")
        #expect(await finishes(scans, change))
    }

    /// A scan published just before the switch and not saved yet: the updater takes it back only
    /// after the list was cleared.
    @Test(.timeLimit(.minutes(1))) func aScanTakenBackAfterTheSwitchToCellularLeavesTheListEmpty() async throws {
        let scans = Scans()
        let home = Self.network(1)
        let clock = NetworkJoinClock.forTests
        let service = try await serviceThatScanned(home, scans, joinClock: clock)
        let firstScan = service.lastScanDate
        let schema = Schema([LocalDevice.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let history = try ScanHistory(defaults: #require(UserDefaults(suiteName: "refresh-retract-\(UUID().uuidString)")))
        let updater = DeviceRecordUpdater(
            discoveryService: service, reconciler: ScanReconciler(context: container.mainContext, history: history),
            currentNetworkProfileID: { nil }, joinClock: clock
        )
        let phone = Phone()
        phone.network = home
        let refresh = DiscoveryRefresh(
            discovery: service, network: { phone.network }, detectsSubnet: { false },
            rescan: { await service.rescanAfterNetworkChange(profile: $0, scans: $1) }
        )
        #expect(await finishes(scans, Task { await service.scanNetwork(profile: home) }))
        #expect(service.lastScanDate != firstScan)

        clock.noteResume()
        phone.network = Self.cellular()
        #expect(await finishes(nil, Task { await refresh.networkChanged(to: phone.network) }))
        #expect(service.discoveredDevices.isEmpty)
        updater.handleScanChange()

        #expect(service.lastScanDate == firstScan, "the scan was taken back")
        #expect(service.discoveredDevices.isEmpty, "the Wi-Fi network's devices stay gone")
    }

    @MainActor
    private final class Asked {
        var scanned: Scanned?
    }

    @MainActor
    private final class Phone {
        var network: NetworkProfile?
    }
}
