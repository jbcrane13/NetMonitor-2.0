import AppKit
import NetMonitorCore
import SwiftData
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// Settings > Data > "Clear All Data…" on a saved store (#952): the real page, its real button and
/// dialog, the app's schema in a file in a temporary folder.
@Suite("Clear All Data on a saved store (#952)", .serialized)
@MainActor
struct ClearAllDataTests {
    /// The control: with nothing measured, the same press empties the store.
    @Test func clearEmptiesAStoreWithNoMeasurements() async throws {
        let page = try Page()
        defer { page.close() }
        try await page.clear()
        try await page.expectLeft(.cleared)
    }

    /// One measurement with its target and one with none; the connectivity history stays.
    @Test func clearEmptiesAStoreWithMeasurements() async throws {
        let page = try Page(measurements: 1, unattached: 1)
        defer { page.close() }
        try await page.clear()
        try await page.expectLeft(.cleared)
    }

    @Test func clearStopsMonitoringAndForgetsItsResults() async throws {
        let page = try Page()
        defer { page.close() }
        let session = page.session
        try await page.startMonitoring()

        try await page.clear()

        try await page.expectLeft(.cleared)
        #expect(!session.isMonitoring)
        #expect(session.latestResults.isEmpty)
        #expect(session.recentLatencies.isEmpty)
    }

    /// The devices' table is gone, so the clear fails after the targets have been deleted.
    @Test func aFailedClearSaysSoAndForgetsItsResults() async throws {
        let page = try Page()
        defer { page.close() }
        try await page.startMonitoring()
        try page.sql("DROP TABLE ZLOCALDEVICE")

        try await page.clear()

        try await HostedWindow.waitUntil("the alert is up") { page.hosted.dialogTexts.contains("Couldn't Clear All Data") }
        #expect(page.hosted.dialogTexts.contains("The clear did not finish."))
        #expect(try ModelContext(page.container).fetchCount(FetchDescriptor<NetworkTarget>()) == 0)
        #expect(!page.session.isMonitoring)
        #expect(page.session.latestResults.isEmpty)
        #expect(page.session.recentLatencies.isEmpty)
        page.picture("clear-failed")
    }

    /// All of Clear runs on the main thread, so its longest hold is what the user sits through.
    @Test(arguments: [(100_000, Duration.milliseconds(500)), (500_000, .seconds(2))])
    func clearHoldsTheMainThreadWithinTheLimit(rows: Int, limit: Duration) async throws {
        let page = try Page(measurements: 1)
        defer { page.close() }
        try page.sql("""
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows - 1))
        INSERT INTO ZTARGETMEASUREMENT (Z_PK, Z_ENT, Z_OPT, ZTARGET, ZISREACHABLE, ZTIMESTAMP, ZLATENCY, ZID)
        SELECT m.Z_PK + n.i, m.Z_ENT, 1, m.ZTARGET, 1, n.i * 6.0, 4.5, randomblob(16) FROM n, ZTARGETMEASUREMENT m;
        UPDATE Z_PRIMARYKEY SET Z_MAX = \(rows) WHERE Z_NAME = 'TargetMeasurement';
        """)
        try #require(try page.left().measurements == rows)

        let heartbeat = Task { @MainActor () -> Duration in
            var worst = Duration.zero
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
                worst = max(worst, ContinuousClock.now - last)
                last = .now
            }
            return worst
        }
        try await page.clear()
        try await HostedWindow.waitUntil("the dialog is gone") { page.hosted.window.attachedSheet == nil }
        try await Task.sleep(for: .milliseconds(500))
        heartbeat.cancel()
        let worst = await heartbeat.value

        print("CLEAR \(rows) rows held the main thread \(worst)")
        try await page.expectLeft(.cleared)
        #expect(worst < limit)
    }
}

private struct Left: Equatable, CustomStringConvertible {
    var targets = 0, measurements = 0, devices = 0, sessions = 0, connectivity = 0

    /// Everything gone but the connectivity history, which Clear keeps.
    static let cleared = Left(connectivity: 1)

    var description: String {
        "targets \(targets), measurements \(measurements), devices \(devices), sessions \(sessions), connectivity \(connectivity)"
    }
}

private actor AnsweringService: NetMonitor_macOS.NetworkMonitorService {
    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        MeasurementResult(targetID: request.id, timestamp: Date(), latency: 4, isReachable: true, errorMessage: nil)
    }
}

/// The real Data page over a seeded store, pressed the way an assistive client presses it.
@MainActor
private final class Page {
    let hosted = HostedWindow()
    let container: ModelContainer
    /// Monitoring over the context the page deletes from, as in the app.
    let session: MonitoringSession
    private let folder: URL
    private let suite = "ClearAllDataTests-\(UUID().uuidString)"
    // A clear that succeeds also resets scan history and suggestions in the app's defaults.
    private let domain = Bundle.main.bundleIdentifier ?? ""
    private let savedDefaults: [String: Any]?

    init(measurements: Int = 0, unattached: Int = 0) throws {
        folder = FileManager.default.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let launch = try MacPersistence.makeOutcome(storeURL: folder.appending(path: "rows.store"), inMemory: false)
        try #require(!launch.isDegraded)
        container = launch.store

        let seed = ModelContext(container)
        let target = NetworkTarget(name: "Gateway", host: "192.168.77.1", targetProtocol: .icmp)
        seed.insert(target)
        for _ in 0..<measurements {
            target.measurements.append(TargetMeasurement(latency: 4, isReachable: true))
        }
        for _ in 0..<unattached {
            seed.insert(TargetMeasurement(latency: 4, isReachable: true))
        }
        seed.insert(LocalDevice(ipAddress: "192.168.77.40", macAddress: "02:00:00:77:00:40"))
        seed.insert(SessionRecord())
        seed.insert(ConnectivityRecord(profileID: UUID(), isOnline: true))
        try seed.save()

        let stub = AnsweringService()
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        session = MonitoringSession(
            modelContext: container.mainContext, anyHTTPService: stub, anyICMPService: stub, anyTCPService: stub, defaults: defaults
        )
        savedDefaults = UserDefaults.standard.persistentDomain(forName: domain)
        #expect(try left() == Left(targets: 1, measurements: measurements + unattached, devices: 1, sessions: 1, connectivity: 1))

        // SwiftUI answers an assistive client's press only once one has asked, as in the other page tests.
        HostedWindow.readTextAsAccessibility(true)
        hosted.show(DataSettingsView().environment(session).modelContainer(container).defaultAppStorage(defaults))
    }

    func close() {
        session.stopMonitoring()
        HostedWindow.readTextAsAccessibility(false)
        hosted.close()
        UserDefaults.standard.setPersistentDomain(savedDefaults ?? [:], forName: domain)
        UserDefaults.standard.removePersistentDomain(forName: suite)
        // Stopping cancels the session's prune timer, which then prunes once: the store has to outlive that.
        Task { [container, session, folder] in
            try? await Task.sleep(for: .seconds(1))
            withExtendedLifetime((container, session)) {
                _ = try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    func startMonitoring() async throws {
        session.startMonitoring()
        try await HostedWindow.waitUntil("a check has been recorded") { !session.recentLatencies.isEmpty }
    }

    /// Presses "Clear All Data…", then "Clear" in its question.
    func clear() async throws {
        try await HostedWindow.waitUntil("the button is on screen") { hosted.element("settings_button_clearData") != nil }
        let button = try #require(hosted.element("settings_button_clearData"))
        // The action answers with a Bool, which `perform(_:)` can't return.
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        let selector = NSSelectorFromString("accessibilityPerformPress")
        let action = try #require(button.method(for: selector))
        _ = unsafeBitCast(action, to: Press.self)(button, selector)
        try await HostedWindow.waitUntil("the question is up") { hosted.window.attachedSheet != nil }
        try #require(hosted.pressInDialog("Clear"))
    }

    func left() throws -> Left {
        let context = ModelContext(container)
        return try Left(
            targets: context.fetchCount(FetchDescriptor<NetworkTarget>()),
            measurements: context.fetchCount(FetchDescriptor<TargetMeasurement>()),
            devices: context.fetchCount(FetchDescriptor<LocalDevice>()),
            sessions: context.fetchCount(FetchDescriptor<SessionRecord>()),
            connectivity: context.fetchCount(FetchDescriptor<ConnectivityRecord>())
        )
    }

    /// Waits for the store to hold `expected`; a clear that fails leaves it as it was.
    func expectLeft(_ expected: Left, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while try left() != expected, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try left() == expected, sourceLocation: sourceLocation)
    }

    func sql(_ statements: String) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sqlite3")
        process.arguments = [folder.appending(path: "rows.store").path, statements]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    /// The dialog over this window, as a PNG in the test's temporary directory.
    func picture(_ name: String) {
        guard let frame = hosted.window.attachedSheet?.contentView?.superview,
              let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
        else { return }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        // A dialog draws no background of its own here, and its light text would vanish on white.
        let backed = NSImage(size: frame.bounds.size, flipped: false) { rect in
            NSColor(white: 0.15, alpha: 1).setFill()
            rect.fill()
            return bitmap.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let url = FileManager.default.temporaryDirectory.appending(path: "\(name).png")
        try? backed.tiffRepresentation.flatMap(NSBitmapImageRep.init)?.representation(using: .png, properties: [:])?.write(to: url)
        print("PICTURE \(url.path)")
    }
}
