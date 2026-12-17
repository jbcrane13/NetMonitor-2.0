import Foundation
import NetMonitorCore
import NetworkScanKit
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

        func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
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
    private func finishes(_ scans: Scans, _ work: Task<Void, Never>, within limit: Duration = .seconds(2)) async -> Bool {
        let done = Done()
        let watcher = Task {
            await work.value
            done.value = true
        }
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !done.value, ContinuousClock.now < deadline {
            scans.gates.forEach { $0.finish() }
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
            discovery: service, network: { phone.network }, rescan: { await service.rescanAfterNetworkChange(profile: $0) }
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

    @MainActor
    private final class Asked {
        var scanned: Scanned?
    }

    @MainActor
    private final class Phone {
        var network: NetworkProfile?
    }
}
