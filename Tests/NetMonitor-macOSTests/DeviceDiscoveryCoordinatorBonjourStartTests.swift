import Foundation
import NetworkScanKit
import SwiftData
import Testing
@testable import NetMonitor_macOS
@testable import NetMonitorCore

/// #886: the Mac's scan waits for its Bonjour browsers without holding the main thread.
@Suite("Coordinator scan while Bonjour browsers start")
@MainActor
struct CoordinatorBonjourStartTests {
    @MainActor
    private final class Runs {
        var total = 0
    }

    /// A coordinator whose browser starts are held until `release` is signalled.
    @MainActor
    private struct Held {
        let release: DispatchSemaphore
        let runs: Runs
        let join: NetworkJoinClock
        let container: ModelContainer
        let live: NetworkProfile
        let coordinator: DeviceDiscoveryCoordinator

        init() throws {
            let release = DispatchSemaphore(value: 0)
            self.release = release
            let runs = Runs()
            self.runs = runs
            join = NetworkJoinClock.forTests
            let (container, context) = try DeviceDiscoveryCoordinatorReconcileTests().makeStore()
            self.container = container
            live = NetworkProfile(
                interfaceName: "en0", ipAddress: "192.0.2.10",
                network: NetworkUtilities.IPv4Network(
                    networkAddress: 0xC000_0200, broadcastAddress: 0xC000_02FF, interfaceAddress: 0xC000_020A, netmask: 0xFFFF_FF00
                ),
                connectionType: .wifi
            )
            coordinator = DeviceDiscoveryCoordinator(
                modelContext: context,
                bonjourScanner: BonjourDiscoveryService(makeBrowser: { _, _ in HeldBrowser(release: release) }),
                networkProfileManager: NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [live] in [live] }),
                pipelineFactory: { _ in
                    let phase = DeviceDiscoveryCoordinatorIdentityTests.FixturePhase(devices: {
                        await MainActor.run { runs.total += 1 }
                        return []
                    })
                    return ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])
                },
                portChecker: { _, _, _ in false },
                scanHistory: .forTesting(),
                dispatcher: DeviceEventDispatcher(),
                joinClock: join,
                gatewayIP: { nil }
            )
        }
    }

    enum Meanwhile: CaseIterable {
        case nothing, stop, networkChange, secondScan
    }

    @Test(arguments: Meanwhile.allCases)
    func theScanWaitsForTheBrowsers(_ meanwhile: Meanwhile) async throws {
        let held = try Held()
        let (release, runs, join, coordinator) = (held.release, held.runs, held.join, held.coordinator)

        // A printer that has missed two scans in 20 minutes: one more saved scan takes it offline.
        let profileID = held.live.id
        let seen = Date().addingTimeInterval(-20 * 60)
        let router = DeviceDiscoveryCoordinatorReconcileTests.device("192.0.2.1", "router", mac: "AA:00:00:00:00:01", latency: 2)
        let printer = DeviceDiscoveryCoordinatorReconcileTests.device("192.0.2.2", "printer", mac: "AA:00:00:00:00:02", latency: 2)
        for (minutes, answering) in [(0.0, [router, printer]), (1, [router]), (2, [router])] {
            coordinator.reconcileScan(answering, profileID: profileID, now: seen.addingTimeInterval(minutes * 60))
        }
        func printerStatus() -> DeviceStatus? {
            coordinator.discoveredDevices.first { $0.hostname == "printer" }?.status
        }
        #expect(coordinator.networkProfile?.id == profileID)
        #expect(printerStatus() == .online)
        let savedScan = coordinator.lastScanTime(for: profileID)

        coordinator.startScan(countsTowardReviewPrompt: false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(coordinator.isScanning)
        #expect(runs.total < 1, "the pipeline waits for the browsers")

        switch meanwhile {
        case .nothing: break
        case .stop:
            coordinator.stopScan()
            #expect(!coordinator.isScanning, "Stop works during a slow start")
        case .networkChange: join.generation.advance()
        case .secondScan:
            coordinator.stopScan()
            coordinator.startScan(countsTowardReviewPrompt: false)
        }
        for _ in 0 ..< 20 {
            release.signal()
        }
        let deadline = ContinuousClock.now + .seconds(15)
        if meanwhile == .networkChange {
            // The replacement waits 2 s, so this is the moment the old scan is dropped.
            while coordinator.isScanning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(runs.total < 1, "dropped before its pipeline")
            #expect(coordinator.lastScanTime(for: profileID) == savedScan, "nothing saved")
            #expect(printerStatus() == .online, "no device marked offline")
        }
        while coordinator.isScanning || (meanwhile != .stop && runs.total < 1), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))

        switch meanwhile {
        case .nothing, .secondScan: #expect(runs.total == 1)
        case .stop: #expect(runs.total < 1)
        // Dropped before its pipeline; the replacement scan is the one that runs.
        case .networkChange: #expect(runs.total == 1)
        }
    }

    enum DuringProbe: CaseIterable {
        case nothing, cancel, networkChange
    }

    /// The identification check waits too, and gives no evidence if it was overtaken meanwhile.
    @Test(arguments: DuringProbe.allCases)
    func theIdentificationProbeWaitsForTheBrowsers(_ meanwhile: DuringProbe) async throws {
        let held = try Held()
        let probe = Task { await held.coordinator.identificationProbe(legacy: UUID()) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(held.runs.total < 1, "the pipeline waits for the browsers")

        switch meanwhile {
        case .nothing: break
        case .cancel: probe.cancel()
        case .networkChange: held.join.generation.advance()
        }
        for _ in 0 ..< 20 {
            held.release.signal()
        }
        let answer = await probe.value

        #expect(held.runs.total == (meanwhile == .nothing ? 1 : 0))
        if meanwhile != .nothing {
            #expect(answer == nil)
        }
    }
}

private struct HeldBrowser: BonjourBrowsing {
    let release: DispatchSemaphore

    func start(queue _: DispatchQueue) {
        _ = release.wait(timeout: .now() + 20)
    }

    func cancel() {}
}
