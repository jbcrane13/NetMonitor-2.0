import Foundation
import NetMonitorCore
import NetworkScanKit
import Testing
@testable import NetMonitor_iOS

/// #718, review round 5: the Map scans the network that was picked when the scan was asked for, and
/// records a scan only when it ran to the end.
@Suite("Network Map: which network a scan is of")
@MainActor
struct NetworkMapSelectionTests {
    /// A gateway detection that takes until the test lets it go, as the real one's pings do.
    private final class GatedGatewayService: GatewayServiceProtocol, @unchecked Sendable {
        let gateway: GatewayInfo? = nil
        let isLoading = false
        let latencyHistory: [Double] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private(set) var isOpen = false

        var detections: Int {
            waiting.count
        }

        func detectGateway() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func open() {
            isOpen = true
            let detecting = waiting
            waiting = []
            detecting.forEach { $0.resume() }
        }
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "network-map-selection-\(UUID().uuidString)"
        return UserDefaults(suiteName: suite) ?? .standard
    }

    private func makeMap(
        _ discovery: GatedDiscoveryService, _ manager: NetworkProfileManager, _ defaults: UserDefaults,
        gateway: any GatewayServiceProtocol = MockGatewayService()
    ) -> NetworkMapViewModel {
        NetworkMapViewModel(
            deviceDiscoveryService: discovery,
            gatewayService: gateway,
            bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: manager,
            pingService: MockPingService(),
            userDefaults: defaults,
            discoveryRefresh: DiscoveryRefresh(discovery: discovery, network: { nil })
        )
    }

    @Test(.timeLimit(.minutes(1))) func twoNetworksPickedDuringGatewayDetectionAreEachScanned() async {
        let defaults = makeDefaults()
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] })
        guard let office = manager.addProfile(gateway: "172.16.1.1", subnet: "172.16.1.0/24", name: "Office"),
              let lab = manager.addProfile(gateway: "172.16.2.1", subnet: "172.16.2.0/24", name: "Lab") else {
            Issue.record("no manual networks")
            return
        }
        let discovery = GatedDiscoveryService()
        discovery.results = [
            office.id: [DiscoveredDevice(ipAddress: "172.16.1.20", latency: 1, discoveredAt: Date(), networkProfileID: office.id)],
            lab.id: [DiscoveredDevice(ipAddress: "172.16.2.30", latency: 1, discoveredAt: Date(), networkProfileID: lab.id)]
        ]
        let gateway = GatedGatewayService()
        let map = makeMap(discovery, manager, defaults, gateway: gateway)

        // The Lab is picked while the Office's gateway detection is still under way.
        let pickedOffice = Task { _ = await map.selectNetwork(id: office.id) }
        await waitUntil({ gateway.detections == 1 }, timeout: .milliseconds(500))
        let pickedLab = Task { _ = await map.selectNetwork(id: lab.id) }
        await waitUntil({ gateway.detections == 2 }, timeout: .milliseconds(500))
        gateway.open()
        let ender = Task {
            while !Task.isCancelled {
                discovery.endScan()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        await pickedOffice.value
        await pickedLab.value
        ender.cancel()

        #expect(discovery.scans.map { $0?.id } == [office.id, lab.id], "each pick scans the network that was picked")
        #expect(manager.profiles.first { $0.id == office.id }?.deviceCount == 1)
        #expect(manager.profiles.first { $0.id == lab.id }?.deviceCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aStoppedScanLeavesNoLastScannedOnItsNetwork() async {
        let defaults = makeDefaults()
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] })
        guard let office = manager.addProfile(gateway: "172.16.1.1", subnet: "172.16.1.0/24", name: "Office") else {
            Issue.record("no manual network")
            return
        }
        let discovery = GatedDiscoveryService()
        let map = makeMap(discovery, manager, defaults)
        // An earlier scan ran to the end and is still current.
        let earlier = Task { await discovery.scanNetwork(profile: nil) }
        await waitUntil { discovery.isScanning }
        discovery.endScan()
        await earlier.value

        let picked = Task { _ = await map.selectNetwork(id: office.id) }
        await waitUntil({ discovery.scans.count == 2 && discovery.isScanning }, timeout: .milliseconds(500))
        map.stopScan()
        let ender = Task {
            while !Task.isCancelled {
                discovery.endScan()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        await picked.value
        ender.cancel()

        #expect(manager.profiles.first { $0.id == office.id }?.lastScanned == nil, "a stopped scan is not a completed one")
    }
}
