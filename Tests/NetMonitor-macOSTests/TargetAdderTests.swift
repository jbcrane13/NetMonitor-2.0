import Foundation
import SwiftData
import Testing
import NetMonitorCore
@testable import NetMonitor_macOS

private actor ReachableService: NetMonitor_macOS.NetworkMonitorService {
    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        MeasurementResult(targetID: request.id, timestamp: Date(), latency: 12, isReachable: true, errorMessage: nil)
    }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@Suite(.serialized)
@MainActor
struct TargetAdderTests {

    // MARK: Add to Targets while monitoring (#563)

    @Test func targetAddedWhileMonitoringGetsAMeasurementWithoutRestart() async throws {
        let (container, context) = try makeStore()
        _ = container
        let first = NetworkTarget(name: "Router", host: "192.0.2.1", targetProtocol: .icmp, checkInterval: 60, isEnabled: true)
        context.insert(first)
        try context.save()

        let session = makeSession(context)
        session.startMonitoring()
        await waitUntil { session.latestResults[first.id] != nil }

        let added = NetworkTarget(name: "Printer", host: "192.0.2.50", targetProtocol: .icmp, checkInterval: 60, isEnabled: true)
        let addedID = added.id
        try TargetAdder.add(added, to: context, session: session)
        await waitUntil { session.latestResults[addedID] != nil }

        #expect(session.isMonitoring == true)
        #expect(session.latestResults[addedID]?.isReachable == true)
        await session.stopMonitoringAndWait()
    }

    @Test func targetAddedWithoutASessionIsStillSaved() throws {
        let (container, context) = try makeStore()
        _ = container
        let added = NetworkTarget(name: "Printer", host: "192.0.2.50", targetProtocol: .icmp, isEnabled: true)
        try TargetAdder.add(added, to: context, session: nil)
        #expect(try context.fetch(FetchDescriptor<NetworkTarget>()).count == 1)
    }

    private func makeSession(_ context: ModelContext) -> MonitoringSession {
        let stub = ReachableService()
        return MonitoringSession(modelContext: context, anyHTTPService: stub, anyICMPService: stub, anyTCPService: stub)
    }

    private func makeStore() throws -> (ModelContainer, ModelContext) {
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        return (container, container.mainContext)
    }
}

@Suite("TargetAdder after failed saves (#1184)", .serialized)
@MainActor
struct TargetAdderSaveFailureTests {
    enum Fault: CaseIterable { case writes, readsAndWrites }

    @Test(.timeLimit(.minutes(2)), arguments: Fault.allCases)
    func failedAddDoesNotAutosaveAfterRecovery(fault: Fault) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "nm-target-add-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "targets.store")
        let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
        try #require(!outcome.isDegraded)
        let container = outcome.store
        let context = container.mainContext
        switch fault {
        case .writes: try sql("CREATE TRIGGER failed_target_write BEFORE INSERT ON ZNETWORKTARGET BEGIN SELECT 1 FROM missing; END", at: url)
        case .readsAndWrites: try sql("ALTER TABLE ZNETWORKTARGET RENAME TO ZNETWORKTARGET_OFFLINE", at: url)
        }
        #expect(throws: (any Error).self) {
            try TargetAdder.add(NetworkTarget(name: "Fixture Sensor", host: "192.0.2.21", targetProtocol: .icmp), to: context, session: nil)
        }
        // Created last, this autosave-on control proves that autosave ran after recovery.
        let control = ModelContext(container)
        #expect(control.autosaveEnabled)
        let marker = NetworkTarget(name: "Fixture Control", host: "203.0.113.70", targetProtocol: .icmp)
        control.insert(marker)
        #expect(throws: (any Error).self) { try control.save() }
        switch fault {
        case .writes: try sql("DROP TRIGGER failed_target_write", at: url)
        case .readsAndWrites: try sql("ALTER TABLE ZNETWORKTARGET_OFFLINE RENAME TO ZNETWORKTARGET", at: url)
        }
        let deadline = ContinuousClock.now + .seconds(40)
        var rows: [NetworkTarget] = []
        repeat {
            rows = try ModelContext(container).fetch(FetchDescriptor<NetworkTarget>())
            if rows.contains(where: { $0.id == marker.id }) { break }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        #expect(rows.contains { $0.id == marker.id }, "the autosave-on control never recovered")
        #expect(rows.allSatisfy { $0.id == marker.id }, "only the control may autosave")
    }

    private func sql(_ command: String, at url: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sqlite3")
        process.arguments = [url.path, command]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
}
