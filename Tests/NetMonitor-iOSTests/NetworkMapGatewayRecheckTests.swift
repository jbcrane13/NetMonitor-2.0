import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore
import NetworkScanKit
import os
import Testing

/// #1115: when the Map checks its gateways again after the phone has moved, and what the card shows meanwhile.
/// Uses the real `GatewayService` with held pings, so a test decides when each check ends.
@MainActor
struct NetworkMapGatewayRecheckTests {
    @MainActor
    private final class MockHeldPingService: PingServiceProtocol {
        private(set) var hosts: [String] = []
        private(set) var mostAtOnce = 0
        private var open: Set<Int> = []
        private var ends: [AsyncStream<PingResult>.Continuation] = []
        func ping(host: String, count _: Int, timeout _: TimeInterval) async -> AsyncStream<PingResult> {
            let (stream, end) = AsyncStream<PingResult>.makeStream()
            open.insert(hosts.count)
            mostAtOnce = max(mostAtOnce, open.count)
            hosts.append(host)
            ends.append(end)
            return stream
        }

        func end(_ index: Int, replied: Bool) {
            guard ends.indices.contains(index) else { return }
            open.remove(index)
            ends[index].yield(PingResult(sequence: 1, host: hosts[index], ttl: 64, time: 2, isTimeout: !replied))
            ends[index].finish()
        }

        func stop() async {}
        func calculateStatistics(_: [PingResult], requestedCount _: Int?) async -> PingStatistics? { nil }
    }

    private struct Place: Sendable { var base: UInt32, ip: String, router: String }
    nonisolated private static let home = Place(base: 0xC633_6400, ip: "198.51.100.20", router: "198.51.100.1")
    nonisolated private static let cafe = Place(base: 0xCB00_7100, ip: "203.0.113.20", router: "203.0.113.1")

    private let routerPings = MockHeldPingService()
    private let savedPings = MockHeldPingService()
    private let place = OSAllocatedUnfairLock(initialState: NetworkMapGatewayRecheckTests.home)
    private let clock = NetworkJoinClock.forTests
    private let discovery = MockDeviceDiscoveryService()
    private let manager: NetworkProfileManager
    private let defaults: UserDefaults
    private let vm: NetworkMapViewModel

    init() throws {
        defaults = try #require(UserDefaults(suiteName: "NetworkMapGatewayRecheckTests.\(UUID().uuidString)"))
        let place = place
        manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: {
            let here = place.withLock { $0 }
            let network = NetworkUtilities.IPv4Network(
                networkAddress: here.base, broadcastAddress: here.base + 255, interfaceAddress: here.base + 20, netmask: 0xFFFF_FF00
            )
            return [NetworkProfile(interfaceName: "en0", ipAddress: here.ip, network: network, connectionType: .wifi)]
        })
        let service = GatewayService(
            pingService: routerPings, gatewayIPProvider: { place.withLock { $0.router } }, routedIPProvider: { place.withLock { $0.router } }
        )
        vm = NetworkMapViewModel(
            deviceDiscoveryService: discovery, gatewayService: service, bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(), networkProfileManager: manager, pingService: savedPings,
            userDefaults: defaults, joinClock: clock
        )
    }

    private var card: String { "\(vm.gateway?.ipAddress ?? "---") \(vm.gatewayHeader.text)" }

    private func expectCard(_ text: String, _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) async {
        await waitUntil({ card == text }, timeout: .seconds(4))
        #expect(card == text, comment, sourceLocation: sourceLocation)
    }

    /// Ends the test when a ping it is about to answer never starts: its check would be awaited for ever.
    private func waitForPings(_ pings: MockHeldPingService, _ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        await waitUntil({ pings.hosts.count >= count }, timeout: .seconds(4))
        try #require(pings.hosts.count == count, sourceLocation: sourceLocation)
    }

    /// Time for something that should not happen.
    private func settle() async { for _ in 0 ..< 200 { await Task.yield() } }

    /// The Map opens, as `NetworkMapView.task` does it.
    private func open() -> Task<Void, Never> {
        Task {
            vm.refreshAvailableNetworks()
            await vm.startScan(forceRefresh: false)
        }
    }

    /// The Map's handler for `.networkProfilesDidChange`.
    private func notify() -> Task<Void, Never> {
        vm.refreshAvailableNetworks()
        return Task { await vm.checkGateways() }
    }

    private func openAndAnswer() async throws {
        let opening = open()
        try await waitForPings(routerPings, 1)
        routerPings.end(0, replied: true)
        await opening.value
        #expect(card == "198.51.100.1 Gateway: Reachable")
    }

    @Test func aHeldCheckAfterAMoveShowsNoOldAddress() async throws {
        try await openAndAnswer()
        place.withLock { $0 = Self.cafe }
        let opening = open()
        try await waitForPings(routerPings, 2)
        #expect(card == "--- Gateway: Checking…")
        routerPings.end(1, replied: false)
        await opening.value
        #expect(card == "203.0.113.1 Gateway: No reply")
    }

    @Test func aMoveToTheSameSubnetChecksAgainAndKeepsTheAddress() async throws {
        try await openAndAnswer()
        clock.noteResume()
        let opening = open()
        try await waitForPings(routerPings, 2)
        #expect(card == "198.51.100.1 Gateway: Checking…")
        routerPings.end(1, replied: false)
        await opening.value
        #expect(card == "198.51.100.1 Gateway: No reply")
    }

    @Test func manyHarmlessUpdatesCostOneCheckAtTheNextOpening() async throws {
        try await openAndAnswer()
        for _ in 0 ..< 5 { clock.noteResume() }
        #expect(card == "198.51.100.1 Gateway: Reachable", "Nothing changes until something may check")
        let opening = open()
        try await waitForPings(routerPings, 2)
        routerPings.end(1, replied: true)
        await opening.value
        await open().value
        #expect(routerPings.hosts.count == 2)
        #expect(card == "198.51.100.1 Gateway: Reachable")
    }

    /// The paired Mac's own network comes with the same notification: the phone hasn't moved then.
    @Test func theNotificationChecksAgainOnlyAfterAMove() async throws {
        try await openAndAnswer()
        await notify().value
        #expect(routerPings.hosts.count == 1)
        place.withLock { $0 = Self.cafe }
        let handler = notify()
        try await waitForPings(routerPings, 2)
        #expect(card == "--- Gateway: Checking…")
        routerPings.end(1, replied: true)
        await handler.value
        #expect(card == "203.0.113.1 Gateway: Reachable")
    }

    @Test func aMoveDuringACheckRunsOneMoreAfterIt() async throws {
        let opening = open()
        try await waitForPings(routerPings, 1)
        place.withLock { $0 = Self.cafe }
        clock.noteResume()
        let handler = notify()
        await expectCard("--- Gateway: Checking…")
        await settle()
        #expect(routerPings.hosts == ["198.51.100.1"], "Never two at once")
        routerPings.end(0, replied: true)
        try await waitForPings(routerPings, 2)
        #expect(routerPings.hosts.last == "203.0.113.1")
        #expect(card == "--- Gateway: Checking…", "The old router's answer isn't shown")
        routerPings.end(1, replied: false)
        await opening.value
        await handler.value
        #expect(routerPings.hosts.count == 2)
        #expect(routerPings.mostAtOnce == 1)
        #expect(card == "203.0.113.1 Gateway: No reply")
    }

    /// The counter moves while the check runs, and nothing else happens: no notification, no opening.
    @Test func aHarmlessUpdateDuringACheckDoesNotLeaveChecking() async throws {
        let opening = open()
        try await waitForPings(routerPings, 1)
        clock.noteResume()
        routerPings.end(0, replied: true)
        await expectCard("198.51.100.1 Gateway: Reachable")
        await settle()
        #expect(card == "198.51.100.1 Gateway: Reachable")
        #expect(routerPings.hosts.count == 1)
        await opening.value
    }

    /// The user leaves the Map during a check and opens it again, before or after that check has ended.
    @Test(arguments: [false, true]) func leavingDuringACheckAndComingBackGetsAnAnswer(beforeItEnds: Bool) async throws {
        let opening = open()
        try await waitForPings(routerPings, 1)
        opening.cancel()
        if !beforeItEnds { await opening.value }
        let again = open()
        try await waitForPings(routerPings, 2)
        routerPings.end(1, replied: true)
        await again.value
        await opening.value
        #expect(card == "198.51.100.1 Gateway: Reachable")
    }

    /// The phone moves and the handler's check runs. The user opens the Map meanwhile, leaves it and opens it again.
    @Test func openingDuringTheHandlersCheckDoesNotStartASecondOne() async throws {
        try await openAndAnswer()
        place.withLock { $0 = Self.cafe }
        let handler = notify()
        try await waitForPings(routerPings, 2)
        let opening = open()
        await settle()
        opening.cancel()
        let again = open()
        await settle()
        try #require(routerPings.hosts.count == 2, "A second check would be awaited for ever")
        routerPings.end(1, replied: true)
        await handler.value
        await again.value
        #expect(routerPings.hosts.count == 2)
        #expect(routerPings.mostAtOnce == 1)
        #expect(card == "203.0.113.1 Gateway: Reachable")
    }

    /// Adds and selects a network the phone isn't on, and answers its first ping and the router's.
    private func selectOffice() async throws {
        let office = try #require(manager.addProfile(gateway: "192.0.2.1", subnet: "192.0.2.0/24", name: "Example Office")).id
        let selecting = Task { await vm.selectNetwork(id: office) }
        try await waitForPings(routerPings, 1)
        try await waitForPings(savedPings, 1)
        routerPings.end(0, replied: true)
        savedPings.end(0, replied: true)
        #expect(await selecting.value)
        await expectCard("192.0.2.1 Gateway: Reachable")
    }

    @Test func aSelectedNetworkIsCheckedAgainWhenOnlyTheCounterMoved() async throws {
        try await selectOffice()
        clock.noteResume()
        let opening = open()
        try await waitForPings(savedPings, 2)
        #expect(card == "192.0.2.1 Gateway: Checking…")
        savedPings.end(1, replied: false)
        await expectCard("192.0.2.1 Gateway: No reply")
        try await waitForPings(routerPings, 2)
        routerPings.end(1, replied: true)
        await opening.value
        #expect(card == "192.0.2.1 Gateway: No reply")
    }

    @Test func aMoveDuringASelectedNetworksPingRestartsItAndDropsTheLateAnswer() async throws {
        let office = try #require(manager.addProfile(gateway: "192.0.2.1", subnet: "192.0.2.0/24", name: "Example Office")).id
        let selecting = Task { await vm.selectNetwork(id: office) }
        try await waitForPings(routerPings, 1)
        try await waitForPings(savedPings, 1)
        routerPings.end(0, replied: true)
        #expect(await selecting.value)
        place.withLock { $0 = Self.cafe }
        let handler = notify()
        try await waitForPings(savedPings, 2)
        savedPings.end(0, replied: true)
        await settle()
        #expect(card == "192.0.2.1 Gateway: Checking…")
        savedPings.end(1, replied: false)
        await expectCard("192.0.2.1 Gateway: No reply")
        try await waitForPings(routerPings, 2)
        routerPings.end(1, replied: true)
        await handler.value
        #expect(card == "192.0.2.1 Gateway: No reply")
    }

    /// The selected network's saved address is the old router's too.
    @Test func aSelectedNetworkWithTheOldRoutersAddressKeepsItsAddress() async throws {
        place.withLock { $0.router = "192.0.2.1" }
        try await selectOffice()
        place.withLock { $0 = Self.cafe }
        let handler = notify()
        try await waitForPings(savedPings, 2)
        #expect(card == "192.0.2.1 Gateway: Checking…")
        savedPings.end(1, replied: false)
        try await waitForPings(routerPings, 2)
        routerPings.end(1, replied: true)
        await handler.value
        await expectCard("192.0.2.1 Gateway: No reply")
    }

    /// Scan never waits for a check that is running (#1038).
    @Test func scanRunsItsOwnCheck() async throws {
        let opening = open()
        try await waitForPings(routerPings, 1)
        let scan = Task { await vm.startScan(forceRefresh: true) }
        try await waitForPings(routerPings, 2)
        routerPings.end(0, replied: true)
        routerPings.end(1, replied: true)
        await opening.value
        await scan.value
        #expect(card == "198.51.100.1 Gateway: Reachable")
    }
}
