import Testing
import Foundation
import NetMonitorCore
import SwiftData
@testable import NetMonitor_macOS

@Suite(
    .serialized,
    .enabled(
        if: ProcessInfo.processInfo.environment["NETMONITOR_953_TIMING"] == "1",
        "Opt-in timing checks for a quiet Mac. Use TEST_RUNNER_NETMONITOR_953_TIMING=1 with xcodebuild."
    )
)
@MainActor
struct MeasurementMainThreadTests {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let limit = Duration.milliseconds(250)

    @Test func savingOneCheckKeepsTheMainThreadResponsive() async throws {
        let fixture = try makeFixture(rows: 120_960, targets: 1, expired: 0)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try open(fixture.url)
        let context = store.mainContext
        let targets = try context.fetch(FetchDescriptor<NetworkTarget>())
        try #require(targets.count == 1)
        let targetID = try #require(targets.first).id
        try #require(try context.fetchCount(FetchDescriptor<TargetMeasurement>()) == 120_960)

        let retention = RetentionSuite("Forever")
        defer { retention.clear() }
        let session = makeSession(context, defaults: retention.defaults)
        var mainThreadHold: Duration?
        session.onTargetResult = { _ in
            // This callback runs just before the real relationship update and save, with no
            // suspension until after the save. Observe when the main actor can run work again.
            let started = ContinuousClock.now
            Task { @MainActor in mainThreadHold = ContinuousClock.now - started }
        }
        session.startMonitoring()
        let deadline = ContinuousClock.now + .seconds(30)
        while mainThreadHold == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        await session.stopMonitoringAndWait()

        let elapsed = try #require(mainThreadHold, "The real monitoring loop must complete a check")
        let measurementID = try #require(session.latestMeasurement(for: targetID)).id
        let reopened = try open(fixture.url)
        let reader = reopened.mainContext
        let saved = try #require(try reader.fetch(FetchDescriptor<TargetMeasurement>(predicate: #Predicate {
            $0.id == measurementID
        })).first)
        try #require(saved.target?.id == targetID && saved.latency == 12)
        try #require(try reader.fetchCount(FetchDescriptor<TargetMeasurement>()) == 120_961)
        print("#953 save: main thread held for \(elapsed), 120,960 existing rows and one check saved")
        #expect(elapsed < limit, "Saving one check held the main thread for \(elapsed)")
    }

    @Test func pruningSixHundredMeasurementsKeepsTheMainThreadResponsive() throws {
        let fixture = try makeFixture(rows: 100_000, targets: 6, expired: 600)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try open(fixture.url)
        let context = store.mainContext
        let cutoff = fixture.cutoff
        let expired = FetchDescriptor<TargetMeasurement>(predicate: #Predicate { $0.timestamp < cutoff })
        try #require(try context.fetchCount(FetchDescriptor<NetworkTarget>()) == 6)
        try #require(try context.fetchCount(FetchDescriptor<TargetMeasurement>()) == 100_000)
        try #require(try context.fetchCount(expired) == 600)

        let retention = RetentionSuite("7 days")
        defer { retention.clear() }
        let session = makeSession(context, defaults: retention.defaults)
        let events = NetworkEventService()
        let healthHistory = HealthScoreHistoryStore()
        let elapsed = ContinuousClock().measure {
            session.pruneOldMeasurements(eventService: events, healthHistory: healthHistory, now: now)
        }

        let reopened = try open(fixture.url)
        let reader = reopened.mainContext
        try #require(try reader.fetchCount(FetchDescriptor<NetworkTarget>()) == 6)
        try #require(try reader.fetchCount(FetchDescriptor<TargetMeasurement>()) == 99_400)
        try #require(try reader.fetchCount(expired) == 0)
        print("#953 prune: main thread held for \(elapsed), 600 of 100,000 rows removed")
        #expect(elapsed < limit, "Pruning measurements held the main thread for \(elapsed)")
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["NETMONITOR_953_BACKLOG"] == "1"),
        arguments: Array(1...5)
    )
    func pruningBacklogMeasuresTheOneOffHold(run: Int) throws {
        let fixture = try makeFixture(rows: 500_000, targets: 6, expired: 400_000)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try open(fixture.url)
        let context = store.mainContext
        let cutoff = fixture.cutoff
        let expired = FetchDescriptor<TargetMeasurement>(predicate: #Predicate { $0.timestamp < cutoff })
        try #require(try context.fetchCount(FetchDescriptor<TargetMeasurement>()) == 500_000)
        try #require(try context.fetchCount(expired) == 400_000)

        let retention = RetentionSuite("7 days")
        defer { retention.clear() }
        let session = makeSession(context, defaults: retention.defaults)
        let events = NetworkEventService()
        let healthHistory = HealthScoreHistoryStore()
        var load = 0.0
        let hasLoad = getloadavg(&load, 1) == 1
        let elapsed = ContinuousClock().measure {
            session.pruneOldMeasurements(eventService: events, healthHistory: healthHistory, now: now)
        }

        let reopened = try open(fixture.url)
        let reader = ModelContext(reopened)
        try #require(try reader.fetchCount(FetchDescriptor<NetworkTarget>()) == 6)
        try #require(try reader.fetchCount(FetchDescriptor<TargetMeasurement>()) == 100_000)
        try #require(try reader.fetchCount(expired) == 0)
        let loadText = hasLoad ? String(format: "%.2f", load) : "unknown"
        print("#953 backlog \(run)/5: main thread held for \(elapsed), 400,000 of 500,000 rows removed, load \(loadText)")
    }

    private func open(_ url: URL) throws -> ModelContainer {
        let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
        try #require(!outcome.isDegraded, "The timed operation must use the file store")
        return outcome.store
    }

    private func makeSession(_ context: ModelContext, defaults: UserDefaults) -> MonitoringSession {
        let stub = MeasurementTimingService()
        return MonitoringSession(modelContext: context, anyHTTPService: stub, anyICMPService: stub, anyTCPService: stub, defaults: defaults)
    }

    private func makeFixture(rows: Int, targets: Int, expired: Int) throws -> (directory: URL, url: URL, cutoff: Date) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "netmonitor-953-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "timing.store")
        let cutoff = try #require(HistoryRetention.sevenDays.cutoff(now: now))
        do {
            try writeTemplates(to: url, targetCount: targets, cutoff: cutoff)
            try expandFixture(at: url, rows: rows - targets, expired: expired, cutoff: cutoff)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return (directory, url, cutoff)
    }

    private func writeTemplates(to url: URL, targetCount: Int, cutoff: Date) throws {
        let store = try open(url)
        let context = store.mainContext
        for index in 0 ..< targetCount {
            let target = NetworkTarget(name: "Fixture \(index)", host: "fixture.invalid", targetProtocol: .icmp, checkInterval: 3600)
            context.insert(target)
            let sample = TargetMeasurement(timestamp: cutoff, latency: 8, isReachable: true)
            sample.target = target
            context.insert(sample)
        }
        try context.save()
    }

    private func expandFixture(at url: URL, rows: Int, expired: Int, cutoff: Date) throws {
        // Populate only the disposable file, outside the timed path. Start with real rows
        // written by MacPersistence so every synthetic measurement has a valid target link.
        let timestamp = cutoff.timeIntervalSinceReferenceDate
        let statement = """
        BEGIN;
        WITH RECURSIVE
          sample(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM sample WHERE i < \(rows)),
          templates AS (SELECT row_number() OVER (ORDER BY Z_PK) - 1 AS slot, Z_ENT, ZTARGET FROM ZTARGETMEASUREMENT)
        INSERT INTO ZTARGETMEASUREMENT (Z_PK, Z_ENT, Z_OPT, ZTARGET, ZISREACHABLE, ZTIMESTAMP, ZLATENCY, ZID)
        SELECT sample.i + 100, templates.Z_ENT, 1, templates.ZTARGET, 1,
               CASE WHEN sample.i <= \(expired) THEN \(timestamp) - sample.i ELSE \(timestamp) + sample.i * 5 END,
               8, randomblob(16)
        FROM sample JOIN templates ON templates.slot = sample.i % (SELECT count(*) FROM templates);
        UPDATE Z_PRIMARYKEY SET Z_MAX = (SELECT MAX(Z_PK) FROM ZTARGETMEASUREMENT) WHERE Z_NAME = 'TargetMeasurement';
        COMMIT;
        """
        let populate = Process()
        populate.executableURL = URL(filePath: "/usr/bin/sqlite3")
        populate.arguments = ["-bail", url.path, statement]
        try populate.run()
        populate.waitUntilExit()
        try #require(populate.terminationStatus == 0, "Could not populate the disposable timing fixture")
    }
}

private actor MeasurementTimingService: NetMonitor_macOS.NetworkMonitorService {
    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        MeasurementResult(targetID: request.id, timestamp: Date(), latency: 12, isReachable: true, errorMessage: nil)
    }
}

@Suite("Measurement store safety (#953)", .serialized)
@MainActor
struct MeasurementStoreSafetyTests {
    @Test func pruneKeepsReadingsAtAndAfterTheCutoff() async throws {
        try await withStore { container, _ in
            let now = Date(timeIntervalSince1970: 1_790_000_000)
            let cutoff = try #require(HistoryRetention.sevenDays.cutoff(now: now))
            let context = container.mainContext
            let target = try insertTarget(in: context)
            let readings = [-1.0, 0, 1].map { offset in
                TargetMeasurement(timestamp: cutoff.addingTimeInterval(offset), latency: 4, isReachable: true)
            }
            for reading in readings {
                reading.target = target
                context.insert(reading)
            }
            try context.save()

            let retention = RetentionSuite("7 days")
            defer { retention.clear() }
            let session = makeSession(context, retention.defaults)
            session.pruneOldMeasurements(eventService: NetworkEventService(), healthHistory: HealthScoreHistoryStore(), now: now)

            let reader = ModelContext(container)
            let remaining = try reader.fetch(FetchDescriptor<TargetMeasurement>(sortBy: [SortDescriptor(\.timestamp)]))
            #expect(remaining.map(\.timestamp) == [cutoff, cutoff.addingTimeInterval(1)])
            let targetIDs = remaining.map { $0.target?.id }
            #expect(targetIDs == [target.id, target.id])
        }
    }

    /// Readings whose save failed wait in the context, where the prune's batch delete can't see them.
    @Test func pruneAlsoDropsExpiredReadingsWhoseSaveFailed() async throws {
        try await withStore { container, url in
            let now = Date(timeIntervalSince1970: 1_790_000_000)
            let cutoff = try #require(HistoryRetention.sevenDays.cutoff(now: now))
            let context = container.mainContext
            context.autosaveEnabled = false
            let target = try insertTarget(in: context)
            func record(_ offset: TimeInterval) -> TargetMeasurement {
                let reading = TargetMeasurement(timestamp: cutoff.addingTimeInterval(offset), latency: 12, isReachable: true)
                reading.target = target
                context.insert(reading)
                return reading
            }
            _ = record(-2)
            try context.save()

            try sql("ALTER TABLE ZTARGETMEASUREMENT RENAME TO ZHIDDENMEASUREMENTS", at: url)
            let expired = record(-1), atCutoff = record(0), newer = record(1)
            #expect(throws: (any Error).self) { try context.save() }
            try sql("ALTER TABLE ZHIDDENMEASUREMENTS RENAME TO ZTARGETMEASUREMENT", at: url)
            let kept = [atCutoff.id, newer.id]

            let retention = RetentionSuite("7 days")
            defer { retention.clear() }
            let session = makeSession(context, retention.defaults)
            try #require(ModelContext(container).fetchCount(FetchDescriptor<TargetMeasurement>()) == 1)
            try #require(context.insertedModelsArray.filter { $0 is TargetMeasurement }.count == 3)
            session.pruneOldMeasurements(eventService: NetworkEventService(), healthHistory: HealthScoreHistoryStore(), now: now)

            // The menu bar can still hold the reading.
            expectMenuBarFields(expired)
            let reopened = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
            try #require(!reopened.isDegraded)
            let left = try ModelContext(reopened.store).fetch(FetchDescriptor<TargetMeasurement>(sortBy: [SortDescriptor(\.timestamp)]))
            #expect(left.map(\.id) == kept)
            let targetIDs = left.map { $0.target?.id }
            #expect(targetIDs == [target.id, target.id])
        }
    }

    @Test func aPrunedReadingKeepsTheFieldsTheMenuBarDisplays() async throws {
        try await withStore { container, _ in
            let context = container.mainContext
            let target = try insertTarget(in: context)
            let targetID = target.id
            let retention = RetentionSuite("7 days")
            defer { retention.clear() }
            let session = makeSession(context, retention.defaults)
            session.startMonitoring()
            let recorded = await waitUntil { session.latestMeasurement(for: targetID) != nil }
            await session.stopMonitoringAndWait()
            try #require(recorded)
            let held = try #require(session.latestMeasurement(for: targetID))
            let cutoff = held.timestamp.addingTimeInterval(1)
            let now = try #require(Calendar.current.date(byAdding: .day, value: 7, to: cutoff))

            session.pruneOldMeasurements(eventService: NetworkEventService(), healthHistory: HealthScoreHistoryStore(), now: now)

            #expect(try ModelContext(container).fetchCount(FetchDescriptor<TargetMeasurement>()) == 0)
            expectMenuBarFields(held)
            let recent = TargetMeasurement(timestamp: now, latency: 3, isReachable: true)
            recent.target = target
            context.insert(recent)
            try context.save()
            expectMenuBarFields(held)
            #expect(try ModelContext(container).fetch(FetchDescriptor<TargetMeasurement>()).map(\.id) == [recent.id])
        }
    }

    @Test func aFailedMeasurementSaveReportsTheErrorAndCommitsNoReading() async throws {
        try await withStore { container, url in
            let context = container.mainContext
            let target = try insertTarget(in: context)
            // The table is empty. Temporarily hide it so the write returns the same missing-table
            // error used to exercise the save failure in DataExportTests.
            try sql("ALTER TABLE ZTARGETMEASUREMENT RENAME TO ZHIDDENMEASUREMENTS", at: url)

            let retention = RetentionSuite("Forever")
            defer { retention.clear() }
            let session = makeSession(context, retention.defaults)
            session.startMonitoring()
            let reported = await waitUntil { session.errorMessage?.hasPrefix("Failed to save measurement:") == true }
            // Leave the refused insert out of the save that records the session's stop.
            context.rollback()
            await session.stopMonitoringAndWait()
            try sql("ALTER TABLE ZHIDDENMEASUREMENTS RENAME TO ZTARGETMEASUREMENT", at: url)

            #expect(reported)
            let reader = ModelContext(container)
            #expect(try reader.fetchCount(FetchDescriptor<TargetMeasurement>()) == 0)
            #expect(try reader.fetch(FetchDescriptor<NetworkTarget>()).map(\.id) == [target.id])
        }
    }

    private func withStore(_ body: (ModelContainer, URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "netmonitor-measurement-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "rows.store")
        do {
            let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
            try #require(!outcome.isDegraded)
            try await body(outcome.store, url)
        }
    }

    private func sql(_ statement: String, at url: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sqlite3")
        process.arguments = ["-bail", url.path, statement]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    private func insertTarget(in context: ModelContext) throws -> NetworkTarget {
        let target = NetworkTarget(name: "Fixture", host: "fixture.invalid", targetProtocol: .icmp, checkInterval: 3600)
        context.insert(target)
        try context.save()
        return target
    }

    private func makeSession(_ context: ModelContext, _ defaults: UserDefaults) -> MonitoringSession {
        let stub = MeasurementTimingService()
        return MonitoringSession(modelContext: context, anyHTTPService: stub, anyICMPService: stub, anyTCPService: stub, defaults: defaults)
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private func expectMenuBarFields(_ reading: TargetMeasurement, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(reading.latency == 12, sourceLocation: sourceLocation)
        #expect(reading.isReachable, sourceLocation: sourceLocation)
        #expect(reading.target?.name == "Fixture", sourceLocation: sourceLocation)
        #expect(reading.target?.host == "fixture.invalid", sourceLocation: sourceLocation)
    }
}
