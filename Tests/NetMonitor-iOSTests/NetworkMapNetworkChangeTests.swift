import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore
import os
import Testing

/// #1115: after the phone joins another network, the Map's card must not keep the old gateway or its result.
@MainActor
struct NetworkMapNetworkChangeTests {
    @MainActor
    private final class Pings: PingServiceProtocol {
        var replies = true
        private(set) var count = 0

        func ping(host: String, count _: Int, timeout _: TimeInterval) async -> AsyncStream<PingResult> {
            count += 1
            let result = PingResult(sequence: 1, host: host, ttl: 64, time: 2, isTimeout: !replies)
            return AsyncStream { continuation in
                continuation.yield(result)
                continuation.finish()
            }
        }

        func stop() async {}
        func calculateStatistics(_: [PingResult], requestedCount _: Int?) async -> PingStatistics? { nil }
    }

    private let pings = Pings()
    private let gateway = MockGatewayService()
    private let phone: OSAllocatedUnfairLock<NetworkProfile>
    private let defaults: UserDefaults
    private let manager: NetworkProfileManager

    nonisolated private static func network(_ base: UInt32, _ address: String) -> NetworkProfile {
        let network = NetworkUtilities.IPv4Network(
            networkAddress: base, broadcastAddress: base + 255, interfaceAddress: base + 20, netmask: 0xFFFF_FF00
        )
        return NetworkProfile(interfaceName: "en0", ipAddress: address, network: network, connectionType: .wifi)
    }

    /// The phone starts on 198.51.100.0/24, whose router answers.
    init() throws {
        defaults = try #require(UserDefaults(suiteName: "NetworkMapNetworkChangeTests.\(UUID().uuidString)"))
        let place = OSAllocatedUnfairLock(initialState: Self.network(0xC633_6400, "198.51.100.20"))
        phone = place
        manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [place.withLock { $0 }] })
        gateway.onDetect = { [weak gateway] in
            let atStart = place.withLock { $0.ipAddress } == "198.51.100.20"
            gateway?.gateway = GatewayInfo(ipAddress: atStart ? "198.51.100.1" : "203.0.113.1", latency: atStart ? 2 : nil)
        }
    }

    private func makeVM() -> NetworkMapViewModel {
        NetworkMapViewModel(
            deviceDiscoveryService: MockDeviceDiscoveryService(), gatewayService: gateway, bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(), networkProfileManager: manager, pingService: pings, userDefaults: defaults,
            joinClock: .forTests
        )
    }

    /// Joins 203.0.113.0/24, whose router is silent, and opens the Map again, as `NetworkMapView` does.
    private func joinAnotherNetworkAndReopen(_ vm: NetworkMapViewModel) async {
        phone.withLock { $0 = Self.network(0xCB00_7100, "203.0.113.20") }
        pings.replies = false
        vm.refreshAvailableNetworks()
        await vm.startScan(forceRefresh: false)
    }

    @Test func thePhonesOwnGatewayFollowsTheNetwork() async {
        let vm = makeVM()
        await vm.startScan(forceRefresh: false)
        #expect(vm.gateway?.ipAddress == "198.51.100.1")
        #expect(vm.gatewayHeader.text == "Gateway: Reachable")

        await joinAnotherNetworkAndReopen(vm)
        #expect(vm.activeNetwork?.ipAddress == "203.0.113.20", "The card names the new network")
        #expect(vm.gateway?.ipAddress == "203.0.113.1")
        #expect(vm.gatewayHeader.text == "Gateway: No reply")
    }

    @Test func aSelectedNetworksAnswerIsCheckedAgainAfterTheMove() async throws {
        let office = try #require(manager.addProfile(gateway: "192.0.2.1", subnet: "192.0.2.0/24", name: "Example Office")).id
        let vm = makeVM()
        await vm.selectNetwork(id: office)
        await waitUntil({ vm.gatewayHeader.text == "Gateway: Reachable" }, timeout: .seconds(2))
        #expect(vm.gatewayHeader.text == "Gateway: Reachable")

        await joinAnotherNetworkAndReopen(vm)
        await waitUntil({ vm.gatewayHeader.text == "Gateway: No reply" }, timeout: .seconds(2))
        #expect(vm.activeNetwork?.id == office)
        #expect(vm.gatewayHeader.text == "Gateway: No reply")
    }

    /// Passes today: opening the Map again on the same network must stay free of new checks.
    @Test(arguments: [false, true])
    func openingTheMapAgainOnTheSameNetworkChecksNothing(withAnotherSelected: Bool) async throws {
        let vm = makeVM()
        if withAnotherSelected {
            let office = try #require(manager.addProfile(gateway: "192.0.2.1", subnet: "192.0.2.0/24", name: "Example Office")).id
            await vm.selectNetwork(id: office)
            await waitUntil({ vm.gatewayHeader.text == "Gateway: Reachable" }, timeout: .seconds(2))
        } else {
            await vm.startScan(forceRefresh: false)
        }
        let checks = (gateway.detectCallCount, pings.count)
        await vm.startScan(forceRefresh: false)
        for _ in 0 ..< 50 { await Task.yield() }
        #expect((gateway.detectCallCount, pings.count) == checks)
    }
}
