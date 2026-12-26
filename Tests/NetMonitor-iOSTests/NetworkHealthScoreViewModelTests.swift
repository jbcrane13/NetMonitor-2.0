import Testing
import Foundation
import Synchronization
@testable import NetMonitor_iOS
import NetMonitorCore

// MARK: - Mock Service

private final class MockNetworkHealthScoreService: NetworkHealthScoreServiceProtocol, @unchecked Sendable {
    var mockScore = NetworkHealthScore(score: 85, grade: "B", latencyMs: 25, packetLoss: 0.02, details: ["latency": "25 ms"])
    var calculateCallCount = 0
    var updateCallCount = 0
    var lastUpdate: (latencyMs: Double?, packetLoss: Double?, isConnected: Bool)?

    func update(
        latencyMs: Double?,
        packetLoss: Double?,
        dnsResponseMs: Double?,
        deviceCount: Int?,
        typicalDeviceCount: Int?,
        isConnected: Bool
    ) {
        updateCallCount += 1
        lastUpdate = (latencyMs, packetLoss, isConnected)
    }

    func calculateScore() async -> NetworkHealthScore {
        calculateCallCount += 1
        return mockScore
    }
}

/// Holds every calculation until `release()`, and notes a cancelled one.
private final class HeldNetworkHealthScoreService: NetworkHealthScoreServiceProtocol, Sendable {
    private struct State {
        var calculateCallCount = 0
        var wasCancelled = false
        var isReleased = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var calculateCallCount: Int { state.withLock { $0.calculateCallCount } }
    var wasCancelled: Bool { state.withLock { $0.wasCancelled } }

    func update(
        latencyMs: Double?,
        packetLoss: Double?,
        dnsResponseMs: Double?,
        deviceCount: Int?,
        typicalDeviceCount: Int?,
        isConnected: Bool
    ) {}

    func calculateScore() async -> NetworkHealthScore {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let isReleased = state.withLock { state in
                    state.calculateCallCount += 1
                    if !state.isReleased {
                        state.waiting.append(continuation)
                    }
                    return state.isReleased
                }
                if isReleased {
                    continuation.resume()
                }
            }
        } onCancel: {
            state.withLock { $0.wasCancelled = true }
        }
        return NetworkHealthScore(score: 85, grade: "B", latencyMs: 25, packetLoss: 0.02, details: [:])
    }

    func release() {
        let waiting = state.withLock { state in
            state.isReleased = true
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }
}

@MainActor
private final class MockPingServiceForHealth: PingServiceProtocol, @unchecked Sendable {
    var mockResults: [PingResult] = []

    func ping(host: String, count: Int, timeout: TimeInterval) async -> AsyncStream<PingResult> {
        let results = mockResults
        return AsyncStream { continuation in
            for r in results { continuation.yield(r) }
            continuation.finish()
        }
    }

    func stop() async {}
    func calculateStatistics(_ results: [PingResult], requestedCount: Int?) async -> PingStatistics? { nil }
}

@MainActor
private final class MockNetworkMonitor: NetworkMonitorServiceProtocol, @unchecked Sendable {
    var isConnected: Bool = true
    var connectionType: ConnectionType = .wifi
    var isExpensive: Bool = false
    var isConstrained: Bool = false
    var statusText: String = "Connected"
    func startMonitoring() {}
    func stopMonitoring() {}
}

// MARK: - Tests

@MainActor
struct NetworkHealthScoreViewModelTests {

    @Test func initialStateIsEmpty() {
        let vm = NetworkHealthScoreViewModel(
            service: MockNetworkHealthScoreService(),
            pingService: MockPingServiceForHealth(),
            networkMonitor: MockNetworkMonitor()
        )
        #expect(vm.currentScore == nil)
        #expect(vm.isCalculating == false)
        #expect(vm.lastUpdated == nil)
        #expect(vm.errorMessage == nil)
    }

    @Test func gradeTextReturnsEmDashWhenNoScore() {
        let vm = NetworkHealthScoreViewModel(
            service: MockNetworkHealthScoreService(),
            pingService: MockPingServiceForHealth(),
            networkMonitor: MockNetworkMonitor()
        )
        #expect(vm.gradeText == "—")
    }

    @Test func scoreValueReturnsZeroWhenNoScore() {
        let vm = NetworkHealthScoreViewModel(
            service: MockNetworkHealthScoreService(),
            pingService: MockPingServiceForHealth(),
            networkMonitor: MockNetworkMonitor()
        )
        #expect(vm.scoreValue == 0)
    }

    @Test func latencyTextReturnsEmDashWhenNoScore() {
        let vm = NetworkHealthScoreViewModel(
            service: MockNetworkHealthScoreService(),
            pingService: MockPingServiceForHealth(),
            networkMonitor: MockNetworkMonitor()
        )
        #expect(vm.latencyText == "—")
    }

    @Test func packetLossTextReturnsEmDashWhenNoScore() {
        let vm = NetworkHealthScoreViewModel(
            service: MockNetworkHealthScoreService(),
            pingService: MockPingServiceForHealth(),
            networkMonitor: MockNetworkMonitor()
        )
        #expect(vm.packetLossText == "—")
    }
}

// MARK: - Async Refresh Tests

@MainActor
struct NetworkHealthScoreViewModelRefreshTests {

    func makeVM(
        score: NetworkHealthScore = NetworkHealthScore(score: 85, grade: "B", latencyMs: 25, packetLoss: 0.02, details: [:]),
        pingResults: [PingResult] = []
    ) -> NetworkHealthScoreViewModel {
        let mockService = MockNetworkHealthScoreService()
        mockService.mockScore = score
        let mockPing = MockPingServiceForHealth()
        mockPing.mockResults = pingResults
        return NetworkHealthScoreViewModel(
            service: mockService,
            pingService: mockPing,
            networkMonitor: MockNetworkMonitor()
        )
    }

    /// Refreshes and waits for the end: `lastUpdated` is set in the turn that finishes a refresh, so
    /// everything else it sets is there too.
    private func finishRefresh(_ vm: NetworkHealthScoreViewModel) async throws {
        vm.refresh()
        await waitUntil({ vm.lastUpdated != nil }, timeout: stallTolerance)
        try #require(vm.lastUpdated != nil, "the refresh finished")
    }

    @Test func refreshSetsLastUpdated() async throws {
        let vm = makeVM()
        try await finishRefresh(vm)
        #expect(vm.lastUpdated != nil)
    }

    @Test func refreshSetsCurrentScore() async throws {
        let score = NetworkHealthScore(score: 72, grade: "C", latencyMs: 80, packetLoss: 0.1, details: [:])
        let vm = makeVM(score: score)
        try await finishRefresh(vm)
        #expect(vm.currentScore?.score == 72)
        #expect(vm.currentScore?.grade == "C")
    }

    @Test func refreshIsNotReentrant() async throws {
        // Held, so the first refresh is still running when the second is asked for.
        let service = HeldNetworkHealthScoreService()
        defer { service.release() }
        let vm = NetworkHealthScoreViewModel(
            service: service,
            pingService: MockPingServiceForHealth(),
            networkMonitor: MockNetworkMonitor()
        )
        vm.refresh()
        await waitUntil({ service.calculateCallCount == 1 }, timeout: stallTolerance)
        try #require(service.calculateCallCount == 1)
        try #require(vm.isCalculating)
        vm.refresh()
        // A second refresh that was let in has cancelled the first by the time `refresh()` returns.
        #expect(!service.wasCancelled)

        service.release()
        await waitUntil({ vm.lastUpdated != nil }, timeout: stallTolerance)
        #expect(vm.lastUpdated != nil)
        #expect(service.calculateCallCount == 1)
    }

    @Test func gradeTextAfterRefresh() async throws {
        let score = NetworkHealthScore(score: 90, grade: "A", latencyMs: 10, packetLoss: 0.0, details: [:])
        let vm = makeVM(score: score)
        try await finishRefresh(vm)
        #expect(vm.gradeText == "A")
    }

    @Test func scoreValueAfterRefresh() async throws {
        let score = NetworkHealthScore(score: 55, grade: "D", latencyMs: 200, packetLoss: 0.15, details: [:])
        let vm = makeVM(score: score)
        try await finishRefresh(vm)
        #expect(vm.scoreValue == 55)
    }

    @Test func latencyTextAfterRefresh() async throws {
        let score = NetworkHealthScore(score: 80, grade: "B", latencyMs: 42, packetLoss: 0.01, details: [:])
        let vm = makeVM(score: score)
        try await finishRefresh(vm)
        #expect(vm.latencyText == "42 ms")
    }

    @Test func packetLossTextAfterRefresh() async throws {
        let score = NetworkHealthScore(score: 75, grade: "C", latencyMs: 30, packetLoss: 0.05, details: [:])
        let vm = makeVM(score: score)
        try await finishRefresh(vm)
        #expect(vm.packetLossText == "5%")
    }

    @Test func refreshWithPingResultsComputesLatency() async throws {
        let results = [
            PingResult(sequence: 1, host: "8.8.8.8", ttl: 64, time: 20.0, isTimeout: false),
            PingResult(sequence: 2, host: "8.8.8.8", ttl: 64, time: 30.0, isTimeout: false),
            PingResult(sequence: 3, host: "8.8.8.8", ttl: 64, time: 0.0, isTimeout: true),
        ]
        let vm = makeVM(pingResults: results)
        try await finishRefresh(vm)
        #expect(vm.currentScore != nil)
    }

    @Test func isCalculatingFalseAfterRefreshCompletes() async throws {
        let vm = makeVM()
        try await finishRefresh(vm)
        #expect(vm.isCalculating == false)
    }
}

// NOTE: Scoring algorithm tests (grade, computeScore) are in the package test target:
// Packages/NetMonitorCore/Tests/NetMonitorCoreTests/NetworkHealthScoreServiceTests.swift
// Those APIs are internal to NetMonitorCore and cannot be accessed from the app test target.
