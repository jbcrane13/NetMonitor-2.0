import Testing
import Foundation
import NetworkScanKit
import SwiftData
@testable import NetMonitor_macOS
@testable import NetMonitorCore

@Suite(.serialized)
@MainActor
struct CompanionMessageHandlerExtendedTests {

    // MARK: - Fixture

    // swiftlint:disable large_tuple
    private func makeFixture(
        activeProfiles: @escaping @Sendable () -> [NetworkProfile] = { [] },
        localInterfaces: @escaping () -> [NetworkUtilities.InterfaceIPv4] = { [] }
    ) throws -> (
        ModelContainer,
        ModelContext,
        CompanionMessageHandler,
        DeviceDiscoveryCoordinator,
        MonitoringSession
    ) {
        // swiftlint:enable large_tuple
        let schema = Schema([
            NetworkTarget.self,
            TargetMeasurement.self,
            SessionRecord.self,
            LocalDevice.self
        ])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = container.mainContext

        let networkProfileManager = NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: activeProfiles)
        let monitoringSession = MonitoringSession(modelContext: context)
        let deviceDiscovery = DeviceDiscoveryCoordinator(
            modelContext: context,
            bonjourScanner: BonjourDiscoveryService(makeBrowser: { _, _ in NoOpScanBrowser() }),
            networkProfileManager: networkProfileManager,
            localInterfaces: localInterfaces,
            // Empty pipeline: `.scanDevices` must not start a real LAN scan from a unit test (#309).
            pipelineFactory: { _ in ScanPipeline(steps: []) },
            scanHistory: .forTesting(),
            dispatcher: DeviceEventDispatcher(),
            joinClock: .forTests
        )

        let handler = CompanionMessageHandler(
            modelContext: context,
            monitoringSession: monitoringSession,
            deviceDiscovery: deviceDiscovery,
            wakeOnLanService: WakeOnLANService(),
            icmpService: ICMPMonitorService(),
            networkProfileManager: networkProfileManager
        )

        return (container, context, handler, deviceDiscovery, monitoringSession)
    }

    // MARK: - statusUpdate Routing

    @Test func generateStatusUpdateReflectsMonitoringState() throws {
        let (container, _, handler, _, _) = try makeFixture()
        _ = container

        let message = handler.generateStatusUpdate()
        guard case .statusUpdate(let payload) = message else {
            #expect(Bool(false), "Expected .statusUpdate")
            return
        }
        // Default state: not monitoring, no targets
        #expect(payload.isMonitoring == false)
        #expect(payload.onlineTargets == 0)
        #expect(payload.offlineTargets == 0)
        #expect(payload.averageLatency == nil)
    }

    @Test func statusUpdateCommandRoutesToGenerateStatusUpdate() async throws {
        let (container, _, handler, _, _) = try makeFixture()
        _ = container

        let response = await handler.handle(.command(CommandPayload(action: .startMonitoring)), from: UUID(), authorization: .always)
        guard case .statusUpdate? = response else {
            #expect(Bool(false), "Expected .statusUpdate response from startMonitoring")
            return
        }
        #expect(true)
    }

    // MARK: - deviceListResponse Generation

    @Test func generateDeviceListWithNoDevicesIsEmpty() throws {
        let (container, _, handler, _, _) = try makeFixture()
        _ = container

        let message = handler.generateDeviceList()
        guard case .deviceList(let payload) = message else {
            #expect(Bool(false), "Expected .deviceList")
            return
        }
        #expect(payload.devices.isEmpty)
    }

    @Test func generateDeviceListMapsMultipleDevices() throws {
        let (container, _, handler, coordinator, _) = try makeFixture()
        _ = container

        coordinator.reconcileScan([
            LocalDiscoveredDevice(ipAddress: "192.168.1.10", macAddress: "AA:BB:CC:DD:EE:10", hostname: "printer"),
            LocalDiscoveredDevice(ipAddress: "192.168.1.11", macAddress: "AA:BB:CC:DD:EE:11", hostname: "camera"),
        ], profileID: nil)

        let message = handler.generateDeviceList()
        guard case .deviceList(let payload) = message else {
            #expect(Bool(false), "Expected .deviceList")
            return
        }
        #expect(payload.devices.count == 2)
        let ips = Set(payload.devices.map(\.ipAddress))
        #expect(ips.contains("192.168.1.10"))
        #expect(ips.contains("192.168.1.11"))
    }

    // MARK: - scanRequest Handling

    @Test func scanDevicesCommandReturnsToolResultSuccess() async throws {
        let local = NetworkProfile(
            interfaceName: "en0", ipAddress: "192.168.1.10",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC0A8_0100, broadcastAddress: 0xC0A8_01FF, interfaceAddress: 0xC0A8_010A, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi
        )
        let (container, _, handler, deviceDiscovery, _) = try makeFixture(
            activeProfiles: { [local] }, localInterfaces: { [("en0", "192.168.1.10")] }
        )
        defer { withExtendedLifetime(container) {} }
        defer { deviceDiscovery.stopScan() }

        let response = await handler.handle(.command(CommandPayload(action: .scanDevices)), from: UUID(), authorization: .always)
        guard case .toolResult(let payload)? = response else {
            #expect(Bool(false), "Expected .toolResult")
            return
        }
        #expect(payload.tool == "deviceScan")
        #expect(payload.success == true)
    }

    @Test("A scan request the Mac can't run is not acknowledged as started (#485)")
    func scanDevicesWithoutLocalNetworkReportsFailure() async throws {
        let (container, _, handler, deviceDiscovery, _) = try makeFixture(activeProfiles: { [] })
        defer { withExtendedLifetime(container) {} }
        defer { deviceDiscovery.stopScan() }

        let response = await handler.handle(.command(CommandPayload(action: .scanDevices)), from: UUID(), authorization: .always)
        guard case .toolResult(let payload)? = response else {
            #expect(Bool(false), "Expected .toolResult")
            return
        }
        #expect(payload.success == false)
        #expect(payload.result == "Not connected to a local network")
        #expect(!deviceDiscovery.isScanning)
        #expect(deviceDiscovery.scanTask == nil)
    }

    @Test func refreshDevicesCommandReturnsDeviceList() async throws {
        let (container, _, handler, _, _) = try makeFixture()
        _ = container

        let response = await handler.handle(.command(CommandPayload(action: .refreshDevices)), from: UUID(), authorization: .always)
        guard case .deviceList? = response else {
            #expect(Bool(false), "Expected .deviceList from refreshDevices")
            return
        }
        #expect(true)
    }

    // MARK: - Malformed / Error Messages

    @Test func malformedCommandWithUnknownActionReturnsError() async throws {
        let (container, _, handler, _, _) = try makeFixture()
        _ = container

        let response = await handler.handle(.command(CommandPayload(action: .portScan)), from: UUID(), authorization: .always)
        guard case .error(let payload)? = response else {
            #expect(Bool(false), "Expected .error for unsupported portScan command")
            return
        }
        #expect(payload.code == "UNSUPPORTED_COMMAND")
        #expect(!payload.message.isEmpty)
    }

    @Test func dnsLookupCommandReturnsUnsupportedError() async throws {
        let (container, _, handler, _, _) = try makeFixture()
        _ = container

        let response = await handler.handle(.command(CommandPayload(action: .dnsLookup)), from: UUID(), authorization: .always)
        guard case .error(let payload)? = response else {
            #expect(Bool(false), "Expected .error for dnsLookup command")
            return
        }
        #expect(payload.code == "UNSUPPORTED_COMMAND")
        #expect(payload.message.contains("dnsLookup"))
    }
}
