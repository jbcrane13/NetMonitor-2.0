import AppKit
import Foundation
import NetMonitorCore
import SwiftData
import SwiftUI
import Testing
@testable import NetMonitor_macOS

@Suite("Connectivity history after failed saves (#1184)", .serialized)
@MainActor
struct ConnectivityHistorySaveTests {
    enum Fault: CaseIterable { case writes, readsAndWrites }
    private final class Clock { var time = Date().addingTimeInterval(-10 * 86400) }
    @MainActor private final class Fixture {
        let folder: URL
        let url: URL
        let container: ModelContainer
        let host: AppConnectivityMonitor
        let first = madeUpNetwork(on: "en0")
        let second = madeUpNetwork(on: "en7")
        let clock = Clock()
        private var fault: Fault?
        init() throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "nm-1184-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            url = folder.appending(path: "history.store")
            let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
            try #require(!outcome.isDegraded)
            container = outcome.store
            container.mainContext.autosaveEnabled = false
            let testClock = clock
            host = AppConnectivityMonitor(
                modelContext: container.mainContext,
                pathEvents: { AsyncStream { _ in } },
                now: { testClock.time },
                schedule: { _, action in action() }
            )
            HostedPageStores.keep(container)
            host.run(for: first)
        }

        func setFault(_ next: Fault) throws {
            fault = next
            switch next {
            case .writes:
                try sql("CREATE TRIGGER failed_write BEFORE INSERT ON ZCONNECTIVITYRECORD BEGIN SELECT 1 FROM missing; END")
            case .readsAndWrites:
                try sql("ALTER TABLE ZCONNECTIVITYRECORD RENAME TO ZCONNECTIVITYRECORD_OFFLINE")
            }
        }

        func recover() throws {
            switch fault {
            case .writes: try sql("DROP TRIGGER failed_write")
            case .readsAndWrites:
                try sql("ALTER TABLE ZCONNECTIVITYRECORD_OFFLINE RENAME TO ZCONNECTIVITYRECORD")
            case nil: break
            }
            fault = nil
        }

        func sql(_ command: String) throws {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/sqlite3")
            process.arguments = [url.path, command]
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }

        func rows() throws -> [ConnectivityRecord] { try ModelContext(container).fetch(FetchDescriptor<ConnectivityRecord>()) }

        func writeProbe() throws {
            let context = ModelContext(container)
            context.insert(ConnectivityRecord(profileID: UUID(), isOnline: true, isSample: true))
            try context.save()
        }

        func change(_ online: Bool) throws { try #require(host.monitor).pathChanged(online: online) }

        func sample(_ latency: Double) throws { try #require(host.monitor).writeSample(latencyMs: latency) }

        func close() {
            host.stop()
            try? recover()
        }
    }

    @Test(arguments: Fault.allCases)
    func anOutageSurvivesFailedSavesAndAppearsOnceOnThePage(fault: Fault) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.setFault(fault)
        try fixture.change(false)
        fixture.clock.time.addTimeInterval(14 * 60)
        try fixture.change(true)
        #expect(throws: (any Error).self) { try fixture.writeProbe() }
        if fault == .readsAndWrites { #expect(throws: (any Error).self) { _ = try fixture.rows() } }
        try fixture.recover()
        try fixture.sample(37)
        let transitions = try fixture.rows().filter { !$0.isSample }
        #expect(transitions.count == 2)
        #expect(Set(transitions.map(\.id)).count == 2)
        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let page = HostedWindow()
        defer { page.close() }
        page.show(UptimeHistoryView(profileID: fixture.first.id).modelContainer(fixture.container))
        try await HostedWindow.waitUntil("one outage in Uptime History") { page.texts.contains("1 outage") }
        #expect(page.texts.filter { $0 == "Went offline" }.count == 1)
        let view = try #require(page.window.contentView?.superview)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let image = try #require(bitmap.representation(using: .png, properties: [:]))
        let path = fixture.folder.appending(path: "uptime-window.png")
        try image.write(to: path)
        print("PICTURE \(path.path)")
    }

    @Test func aFailedCameOnlineStillPreservesUptime() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.change(false)
        fixture.clock.time.addTimeInterval(14 * 60)
        try fixture.setFault(.readsAndWrites)
        try fixture.change(true)
        #expect(throws: (any Error).self) { try fixture.writeProbe() }
        #expect(throws: (any Error).self) { _ = try fixture.rows() }
        try fixture.recover()
        try fixture.sample(37)
        let card = UptimeViewModel(profileID: fixture.first.id, modelContext: ModelContext(fixture.container))
        card.load()
        #expect((card.uptimePct ?? 0) > 99)
        #expect(try fixture.rows().filter { !$0.isSample }.count == 2)
    }

    @Test(arguments: [0, 1, 3])
    func failedSamplesAreDroppedAndGoodSamplesAppearOnce(failed: Int) throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.sample(5)
        try fixture.setFault(.readsAndWrites)
        for number in 0..<failed { try fixture.sample(Double(11 + number)) }
        #expect(throws: (any Error).self) { try fixture.writeProbe() }
        #expect(throws: (any Error).self) { _ = try fixture.rows() }
        try fixture.recover()
        try fixture.sample(37)
        let samples = try fixture.rows().filter(\.isSample)
        #expect(samples.count == 2)
        #expect(Set(samples.map(\.id)).count == 2)
        #expect(Set(samples.compactMap(\.latencyMs)) == [5, 37])
    }

    @Test func failedOfflineTransitionStaysWithItsNetworkAcrossAChange() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.setFault(.readsAndWrites)
        try fixture.change(false)
        #expect(throws: (any Error).self) { try fixture.writeProbe() }
        #expect(throws: (any Error).self) { _ = try fixture.rows() }
        fixture.host.run(for: nil)
        try fixture.recover()
        fixture.host.run(for: fixture.second)
        try fixture.change(true)
        let rows = try fixture.rows().filter { !$0.isSample }
        #expect(rows.count == 2)
        #expect(rows.filter { $0.profileID == fixture.first.id && !$0.isOnline }.count == 1)
        #expect(rows.filter { $0.profileID == fixture.second.id && $0.isOnline }.count == 1)
    }

    @Test("Failed history and starting targets cannot autosave after storage recovers")
    func failedWritesStayPendingOnlyAsPlainTransitions() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try fixture.setFault(.writes)
        try fixture.sql("CREATE TRIGGER failed_target_write BEFORE INSERT ON ZNETWORKTARGET BEGIN SELECT 1 FROM missing; END")
        defer { try? fixture.sql("DROP TRIGGER IF EXISTS failed_target_write") }

        try fixture.change(false)
        fixture.clock.time.addTimeInterval(14 * 60)
        try fixture.change(true)
        let defaults = InMemoryDefaults()
        #expect(throws: (any Error).self) {
            try DefaultTargetsProvider.addMissing(
                to: fixture.container.mainContext, session: nil, defaults: defaults, findRouter: { "192.0.2.1" }
            )
        }

        // The control is created last with autosave on. Its failed save proves the target trigger fired.
        let control = ModelContext(fixture.container)
        #expect(control.autosaveEnabled)
        let marker = NetworkTarget(name: "Fixture Control", host: "203.0.113.70", targetProtocol: .icmp)
        control.insert(marker)
        #expect(throws: (any Error).self) { try control.save() }
        try fixture.recover()
        try fixture.sql("DROP TRIGGER failed_target_write")

        let deadline = ContinuousClock.now + .seconds(40)
        var targets: [NetworkTarget] = []
        repeat {
            targets = try ModelContext(fixture.container).fetch(FetchDescriptor<NetworkTarget>())
            if targets.contains(where: { $0.id == marker.id }) { break }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        #expect(targets.contains { $0.id == marker.id }, "The autosave-on control never recovered")
        #expect(targets.allSatisfy { $0.id == marker.id }, "Failed starting targets must not autosave")
        #expect(try fixture.rows().isEmpty, "Failed history must wait for the next history save")

        try fixture.sample(37)
        let transitions = try fixture.rows().filter { !$0.isSample }
        #expect(transitions.count == 2)
        #expect(Set(transitions.map(\.id)).count == 2)
        #expect(Set(transitions.map(\.isOnline)) == [true, false])
    }
}
