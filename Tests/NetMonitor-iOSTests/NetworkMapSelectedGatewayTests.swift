import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore
import NetworkScanKit
import Testing

/// #1071: with a network selected that the phone isn't on, the Map's card shows that network's gateway.
@MainActor
struct NetworkMapSelectedGatewayTests {
    /// Answers a ping only when the test says so.
    @MainActor
    private final class MockHeldPingService: PingServiceProtocol {
        private(set) var hosts: [String] = []
        private var continuations: [AsyncStream<PingResult>.Continuation] = []

        func ping(host: String, count _: Int, timeout _: TimeInterval) async -> AsyncStream<PingResult> {
            let (stream, continuation) = AsyncStream<PingResult>.makeStream()
            hosts.append(host)
            continuations.append(continuation)
            return stream
        }

        func end(_ index: Int, replied: Bool) {
            guard continuations.indices.contains(index) else { return }
            continuations[index].yield(PingResult(sequence: 1, host: hosts[index], ttl: 64, time: 2, isTimeout: !replied))
            continuations[index].finish()
        }

        func stop() async {}
        func calculateStatistics(_: [PingResult], requestedCount _: Int?) async -> PingStatistics? { nil }
    }

    private let pings = MockHeldPingService()
    private let gateway = MockGatewayService()
    private let discovery = MockDeviceDiscoveryService()
    private let defaults: UserDefaults
    private let manager: NetworkProfileManager

    /// The phone is on 198.51.100.0/24. Its saved gateway is a guess, .1; the detected one is .254.
    init() throws {
        let suite = "NetworkMapSelectedGatewayTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        let base: UInt32 = 0xC633_6400
        let network = NetworkUtilities.IPv4Network(
            networkAddress: base, broadcastAddress: base + 255, interfaceAddress: base + 20, netmask: 0xFFFF_FF00
        )
        let phone = NetworkProfile(interfaceName: "en0", ipAddress: "198.51.100.20", network: network, connectionType: .wifi)
        manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [phone] })
        gateway.gateway = GatewayInfo(ipAddress: "198.51.100.254", latency: 2)
    }

    private func makeVM() -> NetworkMapViewModel {
        NetworkMapViewModel(
            deviceDiscoveryService: discovery, gatewayService: gateway, bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(), networkProfileManager: manager, pingService: pings, userDefaults: defaults,
            joinClock: .forTests
        )
    }

    private func add(_ gateway: String, _ subnet: String) throws -> UUID {
        try #require(manager.addProfile(gateway: gateway, subnet: subnet, name: "Example \(gateway)")).id
    }

    private func waitForPings(_ count: Int) async {
        await waitUntil({ pings.hosts.count == count }, timeout: .seconds(2))
        #expect(pings.hosts.count == count)
    }

    private func waitForHeader(_ text: String, _ vm: NetworkMapViewModel) async {
        await waitUntil({ vm.gatewayHeader.text == text }, timeout: .seconds(2))
        #expect(vm.gatewayHeader.text == text)
    }

    @Test(arguments: [false, true])
    func anotherNetworkShowsItsOwnGatewayAndAnswer(otherReplies: Bool) async throws {
        gateway.gateway = GatewayInfo(ipAddress: "198.51.100.254", latency: otherReplies ? nil : 2)
        let office = try add("192.0.2.1", "192.0.2.0/24")
        let vm = makeVM()

        // Selecting returns with the ping still held: the scan doesn't wait for it.
        await vm.selectNetwork(id: office)
        #expect(discovery.scanCallCount == 1)
        #expect(vm.gateway?.ipAddress == "192.0.2.1")
        #expect(vm.gatewayHeader.text == "Gateway: Checking…")

        await waitForPings(1)
        #expect(pings.hosts == ["192.0.2.1"])
        pings.end(0, replied: otherReplies)
        await waitForHeader(otherReplies ? "Gateway: Reachable" : "Gateway: No reply", vm)
        #expect(vm.gatewayHeader.tone == (otherReplies ? .success : .warning))
    }

    @Test func thePhonesOwnNetworkKeepsTheDetectedGateway() async throws {
        let office = try add("192.0.2.1", "192.0.2.0/24")
        let vm = makeVM()
        await vm.selectNetwork(id: office)
        await waitForPings(1)
        pings.end(0, replied: false)
        await waitForHeader("Gateway: No reply", vm)

        let own = try #require(manager.localProfile?.id)
        await vm.selectNetwork(id: own)
        #expect(vm.gateway?.ipAddress == "198.51.100.254")
        #expect(vm.gatewayHeader.text == "Gateway: Reachable")
        #expect(pings.hosts.count == 1, "The phone's own gateway isn't pinged here")
    }

    /// The card names the network switched to last when none is selected, so its gateway goes with that name.
    @Test func anotherNetworkNamedWithoutASelectionShowsItsOwnGateway() async throws {
        let office = try add("192.0.2.1", "192.0.2.0/24")
        let vm = makeVM()
        #expect(manager.switchProfile(id: office))

        await vm.startScan()
        #expect(vm.selectedNetworkID == nil)
        #expect(vm.activeNetwork?.id == office)
        #expect(vm.gateway?.ipAddress == "192.0.2.1")
        await waitForPings(1)
        pings.end(0, replied: false)
        await waitForHeader("Gateway: No reply", vm)
    }

    /// The card can change network without a scan: the answer it has belongs to the earlier one.
    @Test func anAnswerIsNotShownForAnotherAddress() async throws {
        let office = try add("192.0.2.1", "192.0.2.0/24")
        let lab = try add("203.0.113.1", "203.0.113.0/24")
        let vm = makeVM()
        #expect(manager.switchProfile(id: office))
        await vm.startScan()
        await waitForPings(1)
        pings.end(0, replied: true)
        await waitForHeader("Gateway: Reachable", vm)

        #expect(manager.switchProfile(id: lab))
        #expect(vm.gateway?.ipAddress == "203.0.113.1")
        #expect(vm.gatewayHeader.text == "Gateway: Checking…")

        // The earlier network's answer doesn't stand in for this one's ping either.
        await vm.startScan()
        await waitForPings(2)
        #expect(pings.hosts.last == "203.0.113.1")
        pings.end(1, replied: false)
        await waitForHeader("Gateway: No reply", vm)
    }

    @Test func anEarlierSelectionsLateAnswerIsNotShown() async throws {
        let office = try add("192.0.2.1", "192.0.2.0/24")
        let lab = try add("203.0.113.1", "203.0.113.0/24")
        let vm = makeVM()
        await vm.selectNetwork(id: office)
        await waitForPings(1)
        await vm.selectNetwork(id: lab)
        await waitForPings(2)

        pings.end(1, replied: false)
        await waitForHeader("Gateway: No reply", vm)
        pings.end(0, replied: true)
        for _ in 0 ..< 50 { await Task.yield() }
        #expect(vm.gateway?.ipAddress == "203.0.113.1")
        #expect(vm.gatewayHeader.text == "Gateway: No reply")
    }

    @Test func aSecondScansAnswerReplacesAnEarlierOneForTheSameNetwork() async throws {
        let office = try add("192.0.2.1", "192.0.2.0/24")
        let vm = makeVM()
        await vm.selectNetwork(id: office)
        await waitForPings(1)
        await vm.startScan(forceRefresh: true)
        await waitForPings(2)

        pings.end(0, replied: false)
        for _ in 0 ..< 50 { await Task.yield() }
        #expect(vm.gatewayHeader.text == "Gateway: Checking…", "The newer ping is still running")
        pings.end(1, replied: true)
        await waitForHeader("Gateway: Reachable", vm)
    }

    /// The app remembers the selection, and opening the Map doesn't scan when the list has devices.
    @Test func openingTheMapOnARememberedNetworkChecksItsGatewayOnce() async throws {
        let office = try add("192.0.2.1", "192.0.2.0/24")
        defaults.set(office.uuidString, forKey: AppSettings.Keys.selectedNetworkProfileID)
        discovery.discoveredDevices = [DiscoveredDevice(ipAddress: "192.0.2.50", latency: 5, discoveredAt: Date(), networkProfileID: office)]
        let vm = makeVM()

        await vm.startScan()
        #expect(discovery.scanCallCount == 0)
        await waitForPings(1)
        pings.end(0, replied: true)
        await waitForHeader("Gateway: Reachable", vm)

        await vm.startScan()
        for _ in 0 ..< 50 { await Task.yield() }
        #expect(pings.hosts.count == 1)
    }

    @Test func leavingTheMapDoesNotTurnTheCheckIntoNoReply() async throws {
        let office = try add("192.0.2.1", "192.0.2.0/24")
        defaults.set(office.uuidString, forKey: AppSettings.Keys.selectedNetworkProfileID)
        let (release, continuation) = AsyncStream<Void>.makeStream()
        gateway.gateway = nil
        gateway.onDetect = { for await _ in release {} }
        let vm = makeVM()
        let opening = Task { await vm.startScan() }
        await waitForPings(1)
        opening.cancel()
        continuation.finish()
        await opening.value
        #expect(vm.gatewayHeader.text == "Gateway: Checking…")

        pings.end(0, replied: true)
        await waitForHeader("Gateway: Reachable", vm)
    }

    /// Many networks use the same address, so the phone's gateway can stop matching when it moves.
    @Test func aSharedAddressUsesTheDetectedResultUntilThePhonesGatewayChanges() async throws {
        gateway.gateway = GatewayInfo(ipAddress: "192.0.2.1", latency: nil)
        let office = try add("192.0.2.1", "192.0.2.0/24")
        let vm = makeVM()
        await vm.selectNetwork(id: office)
        #expect(vm.gatewayHeader.text == "Gateway: No reply")

        gateway.onDetect = { [weak gateway] in gateway?.gateway = GatewayInfo(ipAddress: "198.51.100.254", latency: 2) }
        await vm.startScan(forceRefresh: true)
        #expect(vm.gateway?.ipAddress == "192.0.2.1")
        await waitForPings(2)
        pings.end(1, replied: true)
        await waitForHeader("Gateway: Reachable", vm)
    }
}
