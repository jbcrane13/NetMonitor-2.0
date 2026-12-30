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

    /// Stops the test when a task doesn't end: an unexpected ping, which nobody answers, would hang it.
    @discardableResult
    private func finish<T: Sendable>(_ task: Task<T, Never>, sourceLocation: SourceLocation = #_sourceLocation) async throws -> T {
        let ended = OSAllocatedUnfairLock(initialState: false)
        Task {
            _ = await task.value
            ended.withLock { $0 = true }
        }
        await waitUntil({ ended.withLock { $0 } }, timeout: .seconds(4))
        try #require(ended.withLock { $0 }, "The task should end", sourceLocation: sourceLocation)
        return await task.value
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
        try await finish(opening)
        #expect(card == "198.51.100.1 Gateway: Reachable")
    }

    @Test func aHeldCheckAfterAMoveShowsNoOldAddress() async throws {
        try await openAndAnswer()
        place.withLock { $0 = Self.cafe }
        let opening = open()
        try await waitForPings(routerPings, 2)
        #expect(card == "--- Gateway: Checking…")
        routerPings.end(1, replied: false)
        try await finish(opening)
        #expect(card == "203.0.113.1 Gateway: No reply")
    }

    @Test func aMoveToTheSameSubnetChecksAgainAndKeepsTheAddress() async throws {
        try await openAndAnswer()
        clock.noteResume()
        let opening = open()
        try await waitForPings(routerPings, 2)
        #expect(card == "198.51.100.1 Gateway: Checking…")
        routerPings.end(1, replied: false)
        try await finish(opening)
        #expect(card == "198.51.100.1 Gateway: No reply")
    }

    @Test func manyHarmlessUpdatesCostOneCheckAtTheNextOpening() async throws {
        try await openAndAnswer()
        for _ in 0 ..< 5 { clock.noteResume() }
        #expect(card == "198.51.100.1 Gateway: Reachable", "Nothing changes until something may check")
        let opening = open()
        try await waitForPings(routerPings, 2)
        routerPings.end(1, replied: true)
        try await finish(opening)
        try await finish(open())
        #expect(routerPings.hosts.count == 2)
        #expect(card == "198.51.100.1 Gateway: Reachable")
    }

    /// The paired Mac's own network comes with the same notification: the phone hasn't moved then.
    @Test func theNotificationChecksAgainOnlyAfterAMove() async throws {
        try await openAndAnswer()
        try await finish(notify())
        #expect(routerPings.hosts.count == 1)
        place.withLock { $0 = Self.cafe }
        let handler = notify()
        try await waitForPings(routerPings, 2)
        #expect(card == "--- Gateway: Checking…")
        routerPings.end(1, replied: true)
        try await finish(handler)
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
        try await finish(opening)
        try await finish(handler)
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
        try await finish(opening)
    }

    /// The user leaves the Map during a check and opens it again, before or after that check has ended.
    @Test(arguments: [false, true]) func leavingDuringACheckAndComingBackGetsAnAnswer(beforeItEnds: Bool) async throws {
        let opening = open()
        try await waitForPings(routerPings, 1)
        opening.cancel()
        if !beforeItEnds { try await finish(opening) }
        let again = open()
        try await waitForPings(routerPings, 2)
        routerPings.end(1, replied: true)
        try await finish(again)
        try await finish(opening)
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
        try await finish(handler)
        try await finish(again)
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
        #expect(try await finish(selecting))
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
        try await finish(opening)
        #expect(card == "192.0.2.1 Gateway: No reply")
    }

    @Test func aMoveDuringASelectedNetworksPingRestartsItAndDropsTheLateAnswer() async throws {
        let office = try #require(manager.addProfile(gateway: "192.0.2.1", subnet: "192.0.2.0/24", name: "Example Office")).id
        let selecting = Task { await vm.selectNetwork(id: office) }
        try await waitForPings(routerPings, 1)
        try await waitForPings(savedPings, 1)
        routerPings.end(0, replied: true)
        #expect(try await finish(selecting))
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
        try await finish(handler)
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
        try await finish(handler)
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
        try await finish(opening)
        try await finish(scan)
        #expect(card == "198.51.100.1 Gateway: Reachable")
    }

    /// A check runs, the phone moves, and Scan checks the new router. The old check ends last.
    @Test func anOldChecksLateAnswerDoesNotReplaceTheScans() async throws {
        let opening = open()
        try await waitForPings(routerPings, 1)
        place.withLock { $0 = Self.cafe }
        let scan = Task { await vm.startScan(forceRefresh: true) }
        try await waitForPings(routerPings, 2)
        #expect(routerPings.hosts.last == "203.0.113.1")
        routerPings.end(1, replied: false)
        try await finish(scan)
        #expect(card == "203.0.113.1 Gateway: No reply")
        routerPings.end(0, replied: true)
        try await finish(opening)
        #expect(card == "203.0.113.1 Gateway: No reply", "The old router's late answer isn't shown")
        try await finish(open())
        #expect(card == "203.0.113.1 Gateway: No reply")
        #expect(routerPings.hosts.count == 2)
    }

    /// The notification started the selected network's ping. Opening the Map meanwhile doesn't send it again.
    @Test func openingDuringASelectedNetworksPingKeepsThatPing() async throws {
        try await selectOffice()
        clock.noteResume()
        let handler = notify()
        try await waitForPings(savedPings, 2)
        try await waitForPings(routerPings, 2)
        routerPings.end(1, replied: true)
        try await finish(handler)
        try await finish(open())
        #expect(savedPings.hosts.count == 2)
        savedPings.end(1, replied: false)
        await expectCard("192.0.2.1 Gateway: No reply")
    }
}

/// #1038: a Scan while another check runs, on another network or the same one.
extension NetworkMapGatewayRecheckTests {
    /// The other order: the card waits for the Scan's check, and so does someone who opens the Map.
    @Test(arguments: [false, true]) func anOldCheckThatEndsFirstLeavesTheScansCheckRunning(moves: Bool) async throws {
        let opening = open()
        try await waitForPings(routerPings, 1)
        if moves {
            place.withLock { $0 = Self.cafe }
            clock.noteResume()
        }
        let scan = Task { await vm.startScan(forceRefresh: true) }
        try await waitForPings(routerPings, 2)
        routerPings.end(0, replied: true)
        try await finish(opening)
        #expect(vm.gatewayHeader.text == "Gateway: Checking…")

        let again = open()
        await settle()
        try #require(routerPings.hosts.count == 2, "A third check would be awaited for ever")
        routerPings.end(1, replied: false)
        try await finish(scan)
        try await finish(again)
        #expect(card == "\(moves ? "203.0.113.1" : "198.51.100.1") Gateway: No reply")
    }

    /// Someone opens the Map during a Scan's check and leaves again: the Scan's answer stays (#1038).
    @Test func leavingDuringAScansCheckKeepsItsAnswer() async throws {
        let scan = Task { await vm.startScan(forceRefresh: true) }
        try await waitForPings(routerPings, 1)
        let opening = open()
        await settle()
        opening.cancel()
        await settle()
        try #require(routerPings.hosts.count == 1, "A second check would be awaited for ever")
        routerPings.end(0, replied: true)
        try await finish(scan)
        try await finish(opening)
        #expect(card == "198.51.100.1 Gateway: Reachable")
    }
}
