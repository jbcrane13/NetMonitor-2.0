import Testing
import Foundation
import NetworkScanKit
import SwiftData
@testable import NetMonitor_macOS
@testable import NetMonitorCore

@Suite(.serialized)
@MainActor
struct DeviceDiscoveryCoordinatorExtendedTests {

    // MARK: - Helpers

    private func makeInMemoryStore() throws -> (ModelContainer, ModelContext) {
        let schema = Schema([LocalDevice.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        return (container, container.mainContext)
    }

    private func makeCoordinator(
        context: ModelContext,
        interfaces: [NetworkUtilities.InterfaceIPv4] = [("en1", "192.0.2.10")]
    ) -> DeviceDiscoveryCoordinator {
        DeviceDiscoveryCoordinator(
            modelContext: context,
            bonjourScanner: BonjourDiscoveryService(makeBrowser: { _, _ in NoOpScanBrowser() }),
            networkProfileManager: NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [] }),
            localInterfaces: { interfaces },
            // Empty pipeline: lifecycle assertions only, no real LAN scan (#309).
            pipelineFactory: { _ in ScanPipeline(steps: []) },
            scanHistory: .forTesting(),
            dispatcher: DeviceEventDispatcher(),
            joinClock: .forTests,
            gatewayIP: { nil }
        )
    }

    // MARK: - Scan Pipeline Trigger

    @Test func startScanSetsIsScanningTrue() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container
        let coordinator = makeCoordinator(context: context)

        coordinator.startScan()
        #expect(coordinator.isScanning == true)
        coordinator.stopScan()
    }

    @Test func stopScanClearsIsScanningFlag() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container
        let coordinator = makeCoordinator(context: context)

        coordinator.startScan()
        coordinator.stopScan()
        #expect(coordinator.isScanning == false)
    }

    @Test func doubleStartScanDoesNotResetScanProgress() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container
        let coordinator = makeCoordinator(context: context)

        coordinator.startScan()
        let progressAfterFirst = coordinator.scanProgress
        coordinator.startScan() // second call is a no-op while scanning
        #expect(coordinator.scanProgress == progressAfterFirst)
        coordinator.stopScan()
    }

    @Test("No LAN preserves the last scan and refuses a scan before starting Bonjour (#914)")
    func noLocalNetworkPreservesTheLastScan() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let coordinator = makeCoordinator(context: context, interfaces: [
            ("utun0", "198.51.100.10"), ("pdp_ip0", "203.0.113.10"), ("en0", "169.254.2.10"),
        ])
        try #require(coordinator.networkProfile == nil)
        let priorScan = Date(timeIntervalSince1970: 100)
        let priorDevice = LocalDiscoveredDevice(ipAddress: "192.0.2.20", macAddress: "", hostname: "printer")
        try #require(coordinator.reconcileScan([priorDevice], profileID: nil, now: priorScan))
        let row = try #require(coordinator.discoveredDevices.first)
        let generation = coordinator.bonjourScanner.generation

        #expect(!coordinator.rescan(.user(nil)))
        #expect(!coordinator.isScanning)
        #expect(coordinator.scanTask == nil)
        await coordinator.scanTask?.value

        #expect(coordinator.bonjourScanner.generation == generation)
        #expect(coordinator.lastScanTime(for: nil) == priorScan)
        #expect(coordinator.discoveredDevices.map(\.id) == [row.id])
        #expect(coordinator.discoveredDevices.first?.lastSeen == priorScan)
    }

    @Test("A wired en1 and a bridge-only interface can still start a scan without a profile (#914)",
          arguments: ["en1", "bridge0"])
    func localInterfaceAllowsFallback(_ interface: String) async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let coordinator = makeCoordinator(context: context, interfaces: [(interface, "192.0.2.10")])
        try #require(coordinator.networkProfile == nil)
        let generation = coordinator.bonjourScanner.generation

        #expect(coordinator.rescan(.user(nil)))
        await coordinator.scanTask?.value

        #expect(coordinator.bonjourScanner.generation != generation)
    }

    @Test("An identification probe with no local network does not start browsing (#914)")
    func noLocalNetworkRefusesIdentificationProbe() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let coordinator = makeCoordinator(context: context, interfaces: [])
        try #require(coordinator.networkProfile == nil)
        let generation = coordinator.bonjourScanner.generation

        #expect(await coordinator.identificationProbe(legacy: UUID()) == nil)
        #expect(coordinator.bonjourScanner.generation == generation)
        #expect(!coordinator.isProbing)
    }

    // MARK: - Multi-Source Device Merge

    @Test func mergeDeduplicatesDevicesWithSameMAC() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container
        let coordinator = makeCoordinator(context: context)

        // Insert same MAC twice with different IPs
        coordinator.reconcileScan([
            LocalDiscoveredDevice(ipAddress: "192.168.1.5", macAddress: "AA:BB:CC:DD:EE:05", hostname: nil),
        ], profileID: nil)
        coordinator.reconcileScan([
            LocalDiscoveredDevice(ipAddress: "192.168.1.6", macAddress: "AA:BB:CC:DD:EE:05", hostname: "updated-host"),
        ], profileID: nil)

        let devices = try context.fetch(FetchDescriptor<LocalDevice>())
        // Same MAC → only one record; IP updated to latest
        let matching = devices.filter { $0.macAddress == "AA:BB:CC:DD:EE:05" }
        #expect(matching.count == 1)
        #expect(matching[0].ipAddress == "192.168.1.6")
        #expect(matching[0].hostname == "updated-host")
    }

    @Test func mergeInsertsNewDevicesWithEmptyMAC() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container
        let coordinator = makeCoordinator(context: context)

        coordinator.reconcileScan([
            LocalDiscoveredDevice(ipAddress: "192.168.1.20", macAddress: "", hostname: "device-a"),
            LocalDiscoveredDevice(ipAddress: "192.168.1.21", macAddress: "", hostname: "device-b"),
        ], profileID: nil)

        let devices = try context.fetch(FetchDescriptor<LocalDevice>())
        #expect(devices.count == 2)
        let ips = Set(devices.map(\.ipAddress))
        #expect(ips.contains("192.168.1.20"))
        #expect(ips.contains("192.168.1.21"))
    }

    // MARK: - Scan Cancellation

    @Test func scanCancellationSetsIsScanningFalse() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container
        let coordinator = makeCoordinator(context: context)

        coordinator.startScan()
        #expect(coordinator.isScanning == true)
        coordinator.stopScan()
        #expect(coordinator.isScanning == false)
    }

    // MARK: - Empty Results

    @Test func mergeEmptyDiscoveredDevicesLeavesStoreUnchanged() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container
        let coordinator = makeCoordinator(context: context)

        coordinator.reconcileScan([LocalDiscoveredDevice](), profileID: nil)

        let devices = try context.fetch(FetchDescriptor<LocalDevice>())
        #expect(devices.isEmpty)
        #expect(coordinator.discoveredDevices.isEmpty)
    }

    @Test func aScanThatFindsEveryDeviceKeepsThemOnline() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container
        let coordinator = makeCoordinator(context: context)

        coordinator.reconcileScan([
            LocalDiscoveredDevice(ipAddress: "10.0.0.1", macAddress: "00:00:00:00:00:01", hostname: nil),
            LocalDiscoveredDevice(ipAddress: "10.0.0.2", macAddress: "00:00:00:00:00:02", hostname: nil),
        ], profileID: nil)

        let devices = try context.fetch(FetchDescriptor<LocalDevice>())
        #expect(devices.allSatisfy { $0.status == .online })
    }

    @Test func discoveredDevicesIsEmptyBeforeAnyMerge() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container
        let coordinator = makeCoordinator(context: context)
        #expect(coordinator.discoveredDevices.isEmpty)
    }
}

/// Keeps scan-lifecycle tests independent of macOS DNS-SD and the local network.
struct NoOpScanBrowser: BonjourBrowsing {
    func start(queue _: DispatchQueue) {}
    func cancel() {}
}
