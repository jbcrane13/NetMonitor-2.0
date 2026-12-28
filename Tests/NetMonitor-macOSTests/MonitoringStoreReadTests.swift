import Foundation
import NetMonitorCore
import SwiftData
import Testing
@preconcurrency import UserNotifications
@testable import NetMonitor_macOS

/// A store that can't be read doesn't silence the alert rules (#949): the real session, its checks
/// held by the test, and the real dispatcher.
@Suite("Alert rules while the store can't be read (#949)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct MonitoringStoreReadTests {
    @Test func aTargetGoingDownStillFires() async throws {
        try await withRig { rig in
            rig.store.add(AlertRule(name: "Something down", trigger: .wentOffline))
            let router = try rig.addTarget("Router")
            rig.session.startMonitoring()
            try await rig.answer(router, up: true)

            try rig.breakStore()
            try await rig.answer(router, up: false)

            #expect(rig.ruleAlerts == ["Something down"])

            // Readable again: the next reading is saved, and the one taken meanwhile was dropped.
            try rig.restoreStore()
            try await rig.answer(router, up: true)
            #expect(try rig.savedReadings() == [true, true])
        }
    }

    /// Stop writes to the session's row, which ends the app after a failed read unless the row is
    /// read first. `breakStore` makes that failed read.
    @Test func stopStillStopsWhileTheStoreCantBeRead() async throws {
        try await withRig { rig in
            let router = try rig.addTarget("Router")
            rig.session.startMonitoring()
            try await rig.answer(router, up: true)
            let record = try #require(try rig.context.fetch(FetchDescriptor<SessionRecord>()).first)
            let sessionID = record.id

            try rig.breakStore()
            #expect(throws: (any Error).self, "Stop's own read must fail, or the test proves nothing") {
                try rig.context.fetch(FetchDescriptor<SessionRecord>(predicate: #Predicate { $0.id == sessionID }))
            }
            rig.session.stopMonitoring()

            #expect(!rig.session.isMonitoring)
            #expect(record.stoppedAt == nil, "the row couldn't be read, so it was left alone")
            #expect(rig.session.activeTargetIDs().isEmpty, "the checks were cleared")
        }
    }

    /// A scan's report makes the rules forget targets that aren't being checked: the outage's clock
    /// must run through it.
    @Test func anOutageKeepsItsClockThroughAScansReport() async throws {
        try await withRig { rig in
            rig.store.add(AlertRule(name: "Down a while", trigger: .wentOffline, minimumDuration: 0.5))
            let router = try rig.addTarget("Router")
            rig.session.startMonitoring()
            try await rig.answer(router, up: false)

            try rig.breakStore()
            rig.dispatcher.devicesChanged(
                [.firstSeen(DeviceObservation(ipAddress: "192.0.2.9", macAddress: nil, name: "tv"))], devices: [], networkID: nil
            )
            try rig.restoreStore()
            try await Task.sleep(for: .milliseconds(700))
            #expect(rig.ruleAlerts.isEmpty, "Nothing has reported the outage since its time was up")
            try await rig.answer(router, up: false)

            #expect(rig.ruleAlerts == ["Down a while"])
        }
    }

    @Test func aTargetAddedAfterTheLastGoodReadStillFires() async throws {
        try await withRig { rig in
            rig.store.add(AlertRule(name: "Added one down", trigger: .wentOffline, conditions: AlertRuleConditions(device: "Added")))
            let router = try rig.addTarget("Router")
            rig.session.startMonitoring()
            try await rig.answer(router, up: true)

            let added = try rig.addTarget("Added")
            rig.session.monitorAddedTarget(added)
            try rig.breakStore()
            try await rig.answer(added, up: false)

            #expect(rig.ruleAlerts == ["Added one down"])
        }
    }

    @Test(arguments: [false, true])
    func aTargetTurnedOffOrDeletedIsIgnoredWhileTheStoreReads(deleted: Bool) async throws {
        try await withRig { rig in
            rig.store.add(AlertRule(name: "Something down", trigger: .wentOffline))
            let router = try rig.addTarget("Router")
            rig.session.startMonitoring()
            try await rig.answer(router, up: true)

            if deleted {
                rig.context.delete(router)
            } else {
                router.isEnabled = false
            }
            try rig.context.save()
            #expect(!rig.session.activeTargetIDs().contains(rig.ids[0]))
            if !deleted {
                try await rig.answer(router, up: false)
                #expect(rig.ruleAlerts.isEmpty)
            }
        }
    }

    @Test func afterStopAFailedReadNamesNoTargets() async throws {
        try await withRig { rig in
            _ = try rig.addTarget("Router")
            rig.session.startMonitoring()
            rig.session.stopMonitoring()

            try rig.breakStore()

            #expect(rig.session.activeTargetIDs().isEmpty)
        }
    }
}

// MARK: - Rig

/// Runs `body` on a fresh rig and closes it, also when the body throws.
@MainActor
private func withRig(_ body: @MainActor (Rig) async throws -> Void) async throws {
    let rig = try Rig()
    do {
        try await body(rig)
    } catch {
        await rig.close()
        throw error
    }
    await rig.close()
}

@MainActor
private final class Poster: NotificationRequestPosting {
    private(set) var requests: [UNNotificationRequest] = []
    func post(_ request: UNNotificationRequest) { requests.append(request) }
}

/// A session on a store in a file, which the test can make unreadable and put back.
@MainActor
private final class Rig {
    private static var containers: [ModelContainer] = []
    private(set) var session: MonitoringSession!
    private(set) var dispatcher: MacAlertDispatcher!
    let store: AlertRuleStore
    private(set) var ids: [UUID] = []
    private let poster = Poster()
    private let checks = HeldChecks()
    private let suite = "MonitoringStoreRead.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let folder: URL
    private let files: [URL]
    private var container: ModelContainer!
    var context: ModelContext { container.mainContext }
    private var saved: [URL: Data] = [:]

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        folder = FileManager.default.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "rig.store")
        files = ["rig.store", "rig.store-wal", "rig.store-shm"].map { [folder] in folder.appending(path: $0) }
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self, LocalDevice.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
        Self.containers.append(container)
        session = MonitoringSession(
            modelContext: container.mainContext, anyHTTPService: checks, anyICMPService: checks, anyTCPService: checks, defaults: defaults
        )
        store = AlertRuleStore(defaults: defaults)
        dispatcher = MacAlertDispatcher(service: NotificationService(poster: poster, defaults: defaults), store: store, defaults: defaults)
        dispatcher.attach(to: session, discovery: nil)
    }

    /// What the store holds, oldest first: a second context doesn't see what is only pending in the session's.
    func savedReadings() throws -> [Bool] {
        let descriptor = FetchDescriptor<TargetMeasurement>(sortBy: [SortDescriptor(\.timestamp)])
        return try ModelContext(context.container).fetch(descriptor).map(\.isReachable)
    }

    var ruleAlerts: [String] {
        poster.requests.filter { $0.content.categoryIdentifier == NotificationService.ruleMatchCategory }.map(\.content.title)
    }

    func addTarget(_ name: String) throws -> NetworkTarget {
        let target = NetworkTarget(name: name, host: "192.0.2.\(ids.count + 1)", targetProtocol: .icmp, checkInterval: 0.05)
        context.insert(target)
        try context.save()
        ids.append(target.id)
        return target
    }

    /// Answers the target's held check, and returns once the result is recorded: the next check is held.
    func answer(_ target: NetworkTarget, up: Bool) async throws {
        let id = target.id
        try await waitForCheck(of: id)
        await checks.answer(id, up: up)
        try await waitForCheck(of: id)
    }

    private func waitForCheck(of id: UUID) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while await !checks.isHolding(id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await checks.isHolding(id), "no check is under way")
    }

    /// Junk over the store, its log and its index, in place, so the open connection meets it.
    func breakStore() throws {
        for file in files {
            let bytes = try Data(contentsOf: file)
            saved[file] = bytes
            try overwrite(file, with: Data(repeating: 0x5A, count: bytes.count))
        }
        #expect(throws: (any Error).self, "the store must not read, or the test proves nothing") {
            try context.fetch(FetchDescriptor<NetworkTarget>())
        }
    }

    func restoreStore() throws {
        for (file, bytes) in saved {
            try overwrite(file, with: bytes)
        }
        saved = [:]
    }

    private func overwrite(_ file: URL, with bytes: Data) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.write(contentsOf: bytes)
        try handle.truncate(atOffset: UInt64(bytes.count))
    }

    /// Stops, waits for the held checks' tasks to finish, then releases the store and removes its folder.
    /// A check task holds the session while it runs, so the session going away means they have all ended.
    func close() async {
        try? restoreStore()
        session.stopMonitoring()
        await checks.releaseAll()
        weak var running = session
        dispatcher = nil
        session = nil
        let deadline = ContinuousClock.now + .seconds(30)
        while running != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(running == nil, "a check task is still running")
        Self.containers.removeAll { $0 === container }
        container = nil
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Every check waits for the test's answer.
private actor HeldChecks: NetMonitor_macOS.NetworkMonitorService {
    private var waiting: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var isClosed = false

    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        // A check that arrives after the rig closed isn't held: nothing would answer it.
        let up = isClosed ? true : await withCheckedContinuation { waiting[request.id] = $0 }
        return MeasurementResult(
            targetID: request.id, timestamp: Date(), latency: up ? 10 : nil, isReachable: up, errorMessage: nil
        )
    }

    func isHolding(_ id: UUID) -> Bool {
        waiting[id] != nil
    }

    func answer(_ id: UUID, up: Bool) {
        waiting.removeValue(forKey: id)?.resume(returning: up)
    }

    func releaseAll() {
        isClosed = true
        for continuation in waiting.values {
            continuation.resume(returning: true)
        }
        waiting = [:]
    }
}
