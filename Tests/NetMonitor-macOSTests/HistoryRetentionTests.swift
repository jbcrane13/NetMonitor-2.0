import Foundation
import NetMonitorCore
import SwiftData
import Testing
@testable import NetMonitor_macOS

/// A check that never returns until it is cancelled.
private actor PendingMonitorService: NetMonitor_macOS.NetworkMonitorService {
    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        try await Task.sleep(for: .seconds(86_400))
        throw CancellationError()
    }
}

/// History retention on Mac covers measurements, stopped sessions and timeline events (#395).
/// Each test reads its own defaults suite, so none shares global retention state.
@Suite("History retention (macOS)")
@MainActor
struct HistoryRetentionTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func makeContext() throws -> (ModelContainer, ModelContext) {
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        return (container, container.mainContext)
    }

    private func daysAgo(_ days: Double) -> Date {
        now.addingTimeInterval(-days * 86400)
    }

    @Test func pruneRemovesOldStoppedSessionsAndKeepsRecentAndActiveOnes() throws {
        let (container, context) = try makeContext()
        _ = container
        let suite = RetentionSuite("7 days")
        defer { suite.clear() }

        let oldStopped = SessionRecord(startedAt: daysAgo(10), stoppedAt: daysAgo(10), isActive: false)
        let oldActive = SessionRecord(startedAt: daysAgo(10), isActive: true)
        let recentStopped = SessionRecord(startedAt: daysAgo(1), stoppedAt: daysAgo(1), isActive: false)
        [oldStopped, oldActive, recentStopped].forEach { context.insert($0) }
        try context.save()

        MonitoringSession(modelContext: context, defaults: suite.defaults).pruneOldMeasurements(eventService: NetworkEventService(), now: now)

        let remaining = try Set(context.fetch(FetchDescriptor<SessionRecord>()).map(\.id))
        #expect(remaining == [oldActive.id, recentStopped.id])
    }

    @Test func pruneKeepsASessionThatStartedBeforeTheCutoffButStoppedAfterIt() throws {
        let (container, context) = try makeContext()
        _ = container
        let suite = RetentionSuite("7 days")
        defer { suite.clear() }

        let spanning = SessionRecord(startedAt: daysAgo(10), stoppedAt: daysAgo(0.5), isActive: false)
        let endedBeforeCutoff = SessionRecord(startedAt: daysAgo(12), stoppedAt: daysAgo(8), isActive: false)
        context.insert(spanning)
        context.insert(endedBeforeCutoff)
        try context.save()

        MonitoringSession(modelContext: context, defaults: suite.defaults).pruneOldMeasurements(eventService: NetworkEventService(), now: now)

        let remaining = try context.fetch(FetchDescriptor<SessionRecord>()).map(\.id)
        #expect(remaining == [spanning.id])
    }

    @Test func pruneRemovesOldTimelineEvents() throws {
        let (container, context) = try makeContext()
        _ = container
        let suite = RetentionSuite("1 day")
        defer { suite.clear() }

        let events = NetworkEventService()
        let old = NetworkEvent(type: .deviceJoined, timestamp: daysAgo(2), title: "old")
        let recent = NetworkEvent(type: .deviceJoined, timestamp: daysAgo(0.5), title: "recent")
        events.log(old)
        events.log(recent)

        MonitoringSession(modelContext: context, defaults: suite.defaults).pruneOldMeasurements(eventService: events, now: now)

        #expect(events.events.map(\.id) == [recent.id])
    }

    /// Stop cancels the hourly prune timer. That must end it, not make it prune at once (#952).
    @Test func stoppingMonitoringPrunesNothing() async throws {
        // This writes to and prunes the app's own history: go no further unless it is the test host's throwaway one.
        try #require(HistoryFileLocation.current.directory.lastPathComponent == "netmonitor-history-\(getpid())")
        let (container, context) = try makeContext()
        _ = container
        let suite = RetentionSuite("1 day")
        defer { suite.clear() }
        let long = Date(timeIntervalSinceNow: -400 * 86400)
        let target = NetworkTarget(name: "Gateway", host: "192.168.77.1", targetProtocol: .icmp)
        context.insert(target)
        let measurement = TargetMeasurement(timestamp: long, latency: 4, isReachable: true)
        measurement.target = target
        context.insert(measurement)
        try context.save()
        // The timer prunes the app's own event log.
        let event = NetworkEvent(type: .deviceJoined, timestamp: long, title: "old")
        NetworkEventService.shared.log(event)
        defer { NetworkEventService.shared.removeEvents(olderThan: long.addingTimeInterval(1)) }
        let stub = PendingMonitorService()
        let session = MonitoringSession(
            modelContext: context, anyHTTPService: stub, anyICMPService: stub, anyTCPService: stub, defaults: suite.defaults
        )

        session.startMonitoring()
        // Lets the timer reach its sleep.
        try await Task.sleep(for: .milliseconds(200))
        await session.stopMonitoringAndWait()
        // Nothing to wait for: the point is that nothing happens.
        try await Task.sleep(for: .milliseconds(500))

        #expect(try context.fetchCount(FetchDescriptor<TargetMeasurement>()) == 1)
        #expect(NetworkEventService.shared.events.contains { $0.id == event.id })
    }

    @Test func foreverKeepsSessionsAndEvents() throws {
        let (container, context) = try makeContext()
        _ = container
        let suite = RetentionSuite("Forever")
        defer { suite.clear() }

        context.insert(SessionRecord(startedAt: daysAgo(400), stoppedAt: daysAgo(400), isActive: false))
        try context.save()
        let events = NetworkEventService()
        events.log(NetworkEvent(type: .deviceJoined, timestamp: daysAgo(400), title: "ancient"))

        MonitoringSession(modelContext: context, defaults: suite.defaults).pruneOldMeasurements(eventService: events, now: now)

        #expect(try context.fetch(FetchDescriptor<SessionRecord>()).count == 1)
        #expect(events.events.count == 1)
    }
}

/// The unit-test host shares the app's bundle and data, so `NetworkEventService.shared` must
/// save under the temp directory, never the user's Application Support (#491 D2).
@Suite("Event store isolation in the test host")
struct EventStoreTestHostIsolationTests {
    @Test func sharedEventFileIsInATempDirectory() {
        let directory = HistoryFileLocation.current.directory.resolvingSymlinksInPath().path
        let temp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        #expect(directory.hasPrefix(temp), "History directory: \(directory)")
        #expect(!directory.contains("Application Support"), "History directory: \(directory)")
    }
}
