import Foundation
import NetworkScanKit
import Testing
@testable import NetMonitorCore

/// #777: with no local network a scan probes nothing, and says why.
@MainActor
struct NoLocalNetworkScanTests {
    private struct FixturePhase: ScanPhase {
        let id: ScanPhaseID = .arp
        let displayName = "Fixture scan"
        let weight = 1.0

        func execute(context _: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            await accumulator.upsert(DiscoveredDevice(
                ipAddress: "192.0.2.20", hostname: nil, vendor: nil, macAddress: nil, latency: nil, discoveredAt: Date(), source: .local
            ))
            await onProgress(1)
        }
    }

    private final class ConnectedMac: MacConnectionServiceProtocol {
        let connectionState: MacConnectionState = .connected
        let lastDeviceList: DeviceListPayload? = DeviceListPayload(devices: [])
        let connectedMacName: String? = nil
        let isBrowsing = false
        let discoveredMacs: [DiscoveredMac] = []
        private(set) var commands: [CommandAction] = []

        func send(command: CommandPayload) async {
            commands.append(command.action)
        }
    }

    private func makeService(mac: ConnectedMac? = nil, probed: @escaping @MainActor () -> Void) throws -> DeviceDiscoveryService {
        let suite = "NoLocalNetworkScanTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return DeviceDiscoveryService(
            macConnectionService: mac,
            userDefaults: defaults,
            joinClock: NetworkJoinClock(changes: AsyncStream<String> { $0.finish() }),
            postScanDeadline: .seconds(1),
            enrich: { _, _, _ in },
            pipelineFactory: { _, _ in
                probed()
                return ScanPipeline(steps: [.init(phases: [FixturePhase()], concurrent: false)])
            }
        )
    }

    @Test func aScanWithNoLocalNetworkProbesNothingAndKeepsTheLastScan() async throws {
        let mac = ConnectedMac()
        var pipelines = 0
        let service = try makeService(mac: mac) { pipelines += 1 }
        service.localInterfaces = { [(name: "en0", address: "192.0.2.1")] }
        await service.scanNetwork(subnet: nil)
        let date = service.lastScanDate, devices = service.completedScanDevices, commands = mac.commands
        #expect(pipelines == 1 && !devices.isEmpty && !service.lastScanLackedNetwork)

        // Only cellular and a VPN left.
        service.localInterfaces = {
            [(name: "pdp_ip0", address: "10.0.0.2"), (name: "utun3", address: "100.64.0.2")]
        }
        await service.scanNetwork(profile: nil)

        #expect(service.lastScanLackedNetwork)
        #expect(pipelines == 1, "nothing was probed")
        #expect(mac.commands == commands, "the Mac was not asked to scan")
        #expect(service.lastScanDate == date)
        #expect(service.completedScanDevices.map(\.ipAddress) == devices.map(\.ipAddress))
        #expect(service.discoveredDevices.map(\.ipAddress) == devices.map(\.ipAddress))
        #expect(!service.lastScanIsCurrent, "a caller counts no scan")
        #expect(!service.isScanning)
    }

    @Test func aWiredAddressWithNothingOnEn0StillScans() async throws {
        var pipelines = 0
        let service = try makeService { pipelines += 1 }
        service.localInterfaces = { [(name: "en1", address: "192.168.1.20")] }

        await service.scanNetwork(profile: nil)

        #expect(pipelines == 1 && !service.lastScanLackedNetwork)
    }

    @Test(arguments: [
        ("en0", "192.168.1.20", true),
        ("en1", "192.168.1.20", true),
        ("bridge100", "172.20.10.1", true),
        ("en0", "169.254.7.7", false),
        ("pdp_ip0", "10.0.0.2", false),
        ("utun3", "100.64.0.2", false),
        ("lo0", "127.0.0.1", false)
    ])
    func onlyAGivenAddressOnALocalInterfaceCounts(name: String, address: String, counts: Bool) {
        #expect(NetworkUtilities.hasLocalNetwork([(name: name, address: address)]) == counts)
    }
}
