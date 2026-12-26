import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import Testing
@testable import NetMonitor_macOS

/// What an offline scan would still hear: one stray device, so a scan that runs counts the rest as missed.
private struct StrayAnswerPhase: ScanPhase, Sendable {
    let id: ScanPhaseID = "offlineStray"
    let displayName = "Stray"
    let weight: Double = 1.0
    func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
        await accumulator.upsert(DiscoveredDevice(
            ipAddress: "10.20.0.99", hostname: "stray", vendor: nil, macAddress: "AC:DE:48:00:00:99",
            latency: 1, discoveredAt: Date(), source: .local
        ))
    }
}

/// The interfaces a test turns off and on.
@MainActor
private final class Interfaces {
    var up: [NetworkUtilities.InterfaceIPv4] = []
    /// Keeps the test's store alive: the coordinator holds only its context.
    var store: ModelContainer?
}

/// #926: with no local network, a network that was detected automatically isn't scanned.
@Suite("Offline scan refusal (#926)", .serialized)
@MainActor
struct ScanOfflineRefusalTests {
    private let interfaces = Interfaces()
    private let clock = TestClock(Date(timeIntervalSince1970: 1_790_000_000))

    private func make() throws -> (DeviceDiscoveryCoordinator, NetworkProfileManager, NetworkProfile) {
        let network = NetworkUtilities.IPv4Network(
            networkAddress: 0x0A14_0000, broadcastAddress: 0x0A14_00FF, interfaceAddress: 0x0A14_0005, netmask: 0xFFFF_FF00
        )
        let home = NetworkProfile(interfaceName: "en1", ipAddress: "10.20.0.5", network: network, connectionType: .ethernet)
        let manager = NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [home] })
        let schema = Schema([LocalDevice.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        interfaces.store = container
        let coordinator = DeviceDiscoveryCoordinator(
            modelContext: container.mainContext,
            bonjourScanner: BonjourDiscoveryService(),
            networkProfileManager: manager,
            localInterfaces: { [interfaces] in MainActor.assumeIsolated { interfaces.up } },
            pipelineFactory: { _ in ScanPipeline(steps: [ScanPipeline.Step(phases: [StrayAnswerPhase()], concurrent: false)]) },
            portChecker: { _, _, _ in false },
            scanHistory: .forTesting(),
            clock: { [clock] in clock.now },
            dispatcher: DeviceEventDispatcher(),
            joinClock: .forTests
        )
        let saved = try #require(manager.profiles.first { $0.discoveryMethod == .auto })
        return (coordinator, manager, saved)
    }

    @Test func aUsersScanOfADetectedNetworkIsRefusedAndSaid() throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }

        #expect(!coordinator.rescan(.user(home)))
        #expect(!coordinator.isScanning)
        #expect(coordinator.scanLackedNetwork)
    }

    @Test func automaticScansAreRefusedWithoutAWord() throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }

        for reason in [ScanReason.launch, .periodic, .menuBar, .companion, .identified, .networkChanged, .replacement(manual: nil)] {
            #expect(!coordinator.rescan(reason), "\(reason.logLabel)")
        }
        #expect(!coordinator.startScan())
        coordinator.scanNetwork(home)
        #expect(!coordinator.isScanning)
        #expect(!coordinator.scanLackedNetwork)
    }

    @Test func threeOfflineScansOverFifteenMinutesLeaveDevicesAsTheyWere() async throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }
        coordinator.reconcileScan(
            [DeviceDiscoveryCoordinatorReconcileTests.device("10.20.0.2", "nas", mac: "AC:DE:48:00:00:02", latency: 4)],
            profileID: home.id
        )
        let seen = clock.now

        for _ in 0..<3 {
            clock.advance(minutes: 8)
            coordinator.rescan(.periodic)
            coordinator.rescan(.user(home))
            for _ in 0..<500 where coordinator.isScanning {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        let row = try #require(coordinator.discoveredDevices.first { $0.ipAddress == "10.20.0.2" })
        #expect(coordinator.discoveredDevices.count == 1)
        #expect(row.status == .online)
        #expect(row.lastSeen == seen)
        #expect(coordinator.lastScanTime(for: home.id) == seen)
    }

    @Test func aNetworkAddedByHandStillScans() throws {
        let (coordinator, manager, _) = try make()
        defer { coordinator.stopScan() }
        let office = try #require(manager.addProfile(gateway: "10.30.0.1", subnet: "10.30.0.0/24", name: "Office"))

        #expect(coordinator.rescan(.user(office)))
        #expect(coordinator.isScanning)
        #expect(!coordinator.scanLackedNetwork)
    }

    @Test func backOnlineScanWorks() throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }
        coordinator.rescan(.user(home))

        interfaces.up = [("en1", "10.20.0.5")]

        #expect(coordinator.rescan(.user(home)))
        #expect(coordinator.isScanning)
        #expect(!coordinator.scanLackedNetwork)
    }
}
