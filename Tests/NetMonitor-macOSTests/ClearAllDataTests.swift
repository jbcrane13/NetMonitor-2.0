import AppKit
import NetMonitorCore
import os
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
        try await withPage { page in
            try await page.clear()
            try await page.expectLeft(.cleared)
        }
    }

    /// The user clears, opens a network's page and then the menu bar: the starting targets are monitored again (#1146).
    /// The network is one the Mac isn't on: that page has the same button and start, and reads only the store.
    @Test func monitoringWorksAgainAfterClear() async throws {
        try await withPage { page in
            try await page.askToClear()
            #expect(page.hosted.dialogTexts.contains { $0.contains("The targets the app starts with are added again.") })
            page.picture("1146-question")
            try page.confirmClear()
            try await page.expectLeft(.cleared)
            let hosts = try ModelContext(page.container).fetch(FetchDescriptor<NetworkTarget>()).map(\.host)
            #expect(hosts.contains("192.0.2.1"), "the new Gateway is the router of now, not the one deleted")
            #expect(!page.session.isMonitoring)

            HostedPageStores.keep(page.container) // On macOS 26 a closed page's `@Query` crashes at the next save if its store is gone.
            let discovery = try page.showAnotherNetwork()
            try await HostedWindow.waitUntil("the page is monitoring") {
                page.hosted.text("networkDetail_button_monitoringToggle") == "Stop Monitoring"
            }
            try await HostedWindow.waitUntil("all six are checked") { page.session.latestResults.count == 6 }
            page.picture("1146-network-page")

            page.show(MenuBarPopoverView(session: page.session, deviceDiscovery: discovery, onClose: {}))
            page.hosted.window.setContentSize(NSSize(width: 320, height: 520))
            try await HostedWindow.waitUntil("the menu bar lists its first five targets, each with its time") {
                Set(page.hosted.texts).isSuperset(of: ["Apple", "Cloudflare DNS", "Gateway", "Google", "Google DNS", "4ms"])
            }
            page.picture("1146-menu-bar")
        }
    }

    /// Without a router "Gateway" waits. On the store that stands in for one that didn't open, Clear adds nothing and
    /// leaves the wait as it is: the saved list is still there.
    @Test(arguments: [(false, nil, 5), (true, nil, 0), (true, "192.0.2.1", 0)] as [(Bool, String?, Int)])
    func clearWithoutARouterOrWithoutTheSavedStore(isDegraded: Bool, router: String?, targets: Int) async throws {
        try await withPage { page in
            page.defaults.set(router != nil, forKey: DefaultTargetsProvider.gatewayWaitsKey)
            page.show(DataSettingsView(storeIsDegraded: isDegraded, defaults: page.defaults, findRouter: { router }))
            try await page.clear()
            try await page.expectLeft(Left(targets: targets, connectivity: 1))
            #expect(page.defaults.bool(forKey: DefaultTargetsProvider.gatewayWaitsKey) == (!isDegraded || router != nil))
        }
    }

    @Test func aClearThatCannotAddTheStartingTargetsSaysSo() async throws {
        try await withPage { page in
            try page.sql("CREATE TRIGGER broken BEFORE INSERT ON ZNETWORKTARGET BEGIN SELECT 1 FROM missing; END")
            try await page.clear()
            try await HostedWindow.waitUntil("the alert is up") { page.hosted.dialogTexts.contains("Couldn't Clear All Data") }
            #expect(try page.left() == Left(connectivity: 1))
        }
    }

    /// One measurement with its target and one with none; the connectivity history stays.
    @Test func clearEmptiesAStoreWithMeasurements() async throws {
        try await withPage(measurements: 1, unattached: 1) { page in
            try await page.clear()
            try await page.expectLeft(.cleared)
            // What Clear forgets outside the store, it forgets where the page was told to.
            #expect(page.keptOutsideTheStore.isEmpty)
        }
    }

    /// The user clears in the Settings window while a network's page is open and monitoring: the starting targets are
    /// checked without another action (#1180). A check under way at the Clear and answered later counts nowhere.
    @Test func monitoringGoesOnAfterAClearInSettings() async throws {
        try await withPage { page in
            let session = page.session
            let old = try #require(page.container.mainContext.fetch(FetchDescriptor<NetworkTarget>()).first)
            let (oldID, oldHost) = (old.id, old.host)
            old.checkInterval = 0.05
            try page.container.mainContext.save()
            HostedPageStores.keep(page.container) // As in `monitoringWorksAgainAfterClear`.
            let network = HostedWindow()
            defer {
                page.stub.release()
                network.close()
            }
            _ = try page.showAnotherNetwork(in: network)
            try await HostedWindow.waitUntil("the open page is monitoring") { session.latestResults[oldID] != nil }
            page.stub.hold(oldHost)
            try await HostedWindow.waitUntil("a check is under way") { page.stub.isHolding }
            let tasks = Mirror(reflecting: session).children.first { $0.label == "_monitoringTasks" }?.value as? [UUID: Task<Void, Never>]
            let oldCheck = try #require(tasks?[oldID])
            var lateResults = 0
            session.onTargetResult = { lateResults += $0.targetID == oldID ? 1 : 0 }

            try await page.clear()
            try await HostedWindow.waitUntil("Clear has forgotten the old results") { session.latestResults[oldID] == nil }
            page.stub.release()
            await oldCheck.value // It has dealt with its answer, while the new checks run.
            #expect(session.isMonitoring)
            #expect(lateResults == 0, "the deleted target gets no result")
            let ofNoTarget = FetchDescriptor<TargetMeasurement>(predicate: #Predicate { $0.target == nil })
            #expect(try ModelContext(page.container).fetchCount(ofNoTarget) == 0, "no reading is left of the deleted target")

            try await HostedWindow.waitUntil("all six starting targets are checked") { session.latestResults.count == 6 }
            #expect(session.latestResults[oldID] == nil)
            #expect(network.text("networkDetail_button_monitoringToggle") == "Stop Monitoring")
            try await page.expectLeft(Left(targets: 6, measurements: 6, sessions: 1, connectivity: 1))
            page.picture("1180-network-page", of: network)
        }
    }

    @Test(arguments: [false, true])
    func clearAfterAFailedCheckDoesNotLeaveAReading(holdFaultThroughStop: Bool) async throws {
        try await withPage(afterClosing: { url in
            let launch = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
            try #require(!launch.isDegraded)
            let reader = ModelContext(launch.store)
            let readings = try reader.fetch(FetchDescriptor<TargetMeasurement>())
            // Fault the target names before checking the count, as an export would.
            let targetNames = readings.map { $0.target?.name }
            #expect(targetNames.isEmpty)
            #expect(try reader.fetchCount(FetchDescriptor<NetworkTarget>()) == 6)
            return launch.store
        }) { page in
            let context = page.container.mainContext
            context.autosaveEnabled = false
            let rename = "ALTER TABLE ZTARGETMEASUREMENT RENAME TO ZHIDDENMEASUREMENTS"
            let restore = "ALTER TABLE ZHIDDENMEASUREMENTS RENAME TO ZTARGETMEASUREMENT"
            var faultActive = false
            @MainActor func restoreTable() throws {
                guard faultActive else { return }
                try page.sql(restore)
                faultActive = false
            }
            defer {
                page.session.onTargetResult = nil
                page.session.onMonitoringStopped = nil
                try? restoreTable()
            }

            let target = try #require(context.fetch(FetchDescriptor<NetworkTarget>()).first)
            target.checkInterval = 0.05
            try context.save()
            var checks = 0
            var injectFault: Result<Void, any Error>?
            page.session.onTargetResult = { _ in
                checks += 1
                guard checks == 2 else { return }
                // A good first save loads the inverse on V4 before the store fault is introduced.
                page.silenceChecks()
                injectFault = Result {
                    try #require(try page.left().measurements == 1)
                    try page.sql(rename)
                    faultActive = true
                }
            }
            page.session.startMonitoring()
            try await HostedWindow.waitUntil("the check save failed") {
                if case .failure? = injectFault { return true }
                return page.session.errorMessage?.hasPrefix("Failed to save measurement:") == true
            }
            try #require(injectFault).get()
            try #require(checks == 2)
            try #require(context.insertedModelsArray.filter { $0 is TargetMeasurement }.count == 1)
            try await page.askToClear()

            var pendingOnStop: Result<Int, any Error>?
            if holdFaultThroughStop {
                // Keep the same fault active for Stop's save. Restore the table before Clear deletes from it.
                page.session.onMonitoringStopped = {
                    pendingOnStop = Result {
                        let count = context.insertedModelsArray.filter { $0 is TargetMeasurement }.count
                        try restoreTable()
                        return count
                    }
                }
            } else {
                try restoreTable()
            }

            try page.confirmClear()
            // Clear removes what is kept outside the store only once its last save has worked, so it finished without an alert.
            try await HostedWindow.waitUntil("Clear has finished and forgotten the results") {
                page.keptOutsideTheStore.isEmpty && page.session.latestResults.isEmpty
            }
            if holdFaultThroughStop {
                let pending = try #require(pendingOnStop)
                #expect(try pending.get() == 1, "The failed check is still pending when Clear begins deleting")
            }
        }
    }

    /// The devices' table is gone, so the clear fails after the targets have been deleted.
    @Test func aFailedClearSaysSoAndForgetsItsResults() async throws {
        try await withPage { page in
            try await page.startMonitoring()
            let target = try #require(ModelContext(page.container).fetch(FetchDescriptor<NetworkTarget>()).first).id
            page.ruleStore.link(target: target, to: UUID())
            try page.sql("DROP TABLE ZLOCALDEVICE")

            try await page.clear()

            try await HostedWindow.waitUntil("the alert is up") { page.hosted.dialogTexts.contains("Couldn't Clear All Data") }
            #expect(page.hosted.dialogTexts.contains("The clear did not finish."))
            #expect(try ModelContext(page.container).fetchCount(FetchDescriptor<NetworkTarget>()) == 0)
            #expect(!page.session.isMonitoring)
            #expect(page.session.latestResults.isEmpty)
            #expect(page.session.recentLatencies.isEmpty)
            #expect(page.ruleStore.device(forTarget: target) == nil, "the deleted target keeps its device link")
            page.picture("clear-failed")
        }
    }

    @Test func aFailedTargetDeleteLeavesNoMeasurements() async throws {
        try await withPage(measurements: 1, unattached: 1) { page in
            let target = try #require(ModelContext(page.container).fetch(FetchDescriptor<NetworkTarget>()).first).id
            let device = UUID()
            page.ruleStore.link(target: target, to: device)
            try page.sql("""
            CREATE TRIGGER refuse_target_delete BEFORE DELETE ON ZNETWORKTARGET
            BEGIN SELECT RAISE(ABORT, 'fixture refuses target delete'); END;
            """)
            try await page.startMonitoring()

            try await page.clear()

            try await HostedWindow.waitUntil("the alert is up") { page.hosted.dialogTexts.contains("Couldn't Clear All Data") }
            #expect(page.ruleStore.device(forTarget: target) == device)
            #expect(!page.session.isMonitoring, "the target is still there, and stays unchecked after a failed Clear (#1180)")
            #expect(try page.left() == Left(targets: 1, measurements: 0, devices: 1, sessions: 2, connectivity: 1))
        }
    }

    /// All of Clear runs on the main thread, so its longest hold is what the user sits through.
    /// The limits catch a return to the row-by-row delete (#952); they aren't the acceptance numbers.
    @Test(arguments: [(100_000, Duration.seconds(2)), (500_000, .seconds(6))])
    func clearHoldsTheMainThreadWithinTheLimit(rows: Int, limit: Duration) async throws {
        try await withPage(measurements: 1) { page in
            try page.sql("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows - 1))
            INSERT INTO ZTARGETMEASUREMENT (Z_PK, Z_ENT, Z_OPT, ZTARGET, ZISREACHABLE, ZTIMESTAMP, ZLATENCY, ZID)
            SELECT m.Z_PK + n.i, m.Z_ENT, 1, m.ZTARGET, 1, n.i * 6.0, 4.5, randomblob(16) FROM n, ZTARGETMEASUREMENT m;
            UPDATE Z_PRIMARYKEY SET Z_MAX = \(rows) WHERE Z_NAME = 'TargetMeasurement';
            """)
            try #require(try page.left().measurements == rows)

            try await page.askToClear()
            let heartbeat = Heartbeat()
            defer { heartbeat.stop() }
            // Not before the first timestamp is taken, or the hold could go unmeasured.
            try await HostedWindow.waitUntil("the heartbeat is beating") { heartbeat.beats > 0 }
            try page.confirmClear()
            try await HostedWindow.waitUntil("the dialog is gone") { page.hosted.window.attachedSheet == nil }
            try await page.expectLeft(.cleared)
            // A beat after the clear, so that its hold is in `worst`.
            let beats = heartbeat.beats
            try await HostedWindow.waitUntil("another beat") { heartbeat.beats > beats }
            let worst = heartbeat.worst

            print("CLEAR \(rows) rows held the main thread \(worst)")
            #expect(worst < limit)
        }
    }
}

/// Runs `body` on a page over a fresh store, then lets the page go before its folder is deleted.
@MainActor
private func withPage(
    measurements: Int = 0,
    unattached: Int = 0,
    afterClosing: ((URL) throws -> ModelContainer)? = nil,
    _ body: (Page) async throws -> Void
) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "ClearAllDataTests-\(UUID().uuidString)")
    weak var held: ModelContainer?
    let result: Result<Void, any Error>
    do {
        let page = try Page(in: folder, measurements: measurements, unattached: unattached)
        held = page.container
        do {
            try await body(page)
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await page.close()
    }
    func waitForRelease() async throws {
        for _ in 0..<100 where held != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    try await waitForRelease()
    // A store deleted while it is open is reported by SQLite; one still held stays for the system to clear.
    defer {
        if held == nil {
            try? FileManager.default.removeItem(at: folder)
        } else {
            print("KEPT \(folder.lastPathComponent)")
        }
    }
    try result.get()
    if let afterClosing {
        try #require(held == nil, "The store must close before it is reopened")
        try autoreleasepool { held = try afterClosing(folder.appending(path: "rows.store")) }
        try await waitForRelease()
    }
}

private struct Left: Equatable, CustomStringConvertible {
    var targets = 0, measurements = 0, devices = 0, sessions = 0, connectivity = 0

    /// Everything gone but the connectivity history, which Clear keeps; the starting targets are back (#1146).
    static let cleared = Left(targets: 6, connectivity: 1)

    var description: String {
        "targets \(targets), measurements \(measurements), devices \(devices), sessions \(sessions), connectivity \(connectivity)"
    }
}

/// The longest the main actor went between two 10 ms beats.
@MainActor
private final class Heartbeat {
    private(set) var beats = 0
    private(set) var worst = Duration.zero
    private var task: Task<Void, Never>?

    init() {
        task = Task { [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
                guard let self else { return }
                worst = max(worst, ContinuousClock.now - last)
                last = .now
                beats += 1
            }
        }
    }

    func stop() {
        task?.cancel()
    }
}

/// Answers every check until it is silenced; from then on no check ever returns.
actor AnsweringService: NetMonitor_macOS.NetworkMonitorService {
    private struct Hold { var host: String?, check: CheckedContinuation<Void, Never>? }

    nonisolated let silenced = OSAllocatedUnfairLock(initialState: false)
    nonisolated private let held = OSAllocatedUnfairLock(initialState: Hold())

    nonisolated var isHolding: Bool { held.withLock { $0.check != nil } }

    /// The next check of `host` is answered only after `release()`, even if it is cancelled meanwhile.
    nonisolated func hold(_ host: String) { held.withLock { $0.host = host } }

    nonisolated func release() {
        held.withLock {
            $0.check?.resume()
            ($0.host, $0.check) = (nil, nil)
        }
    }

    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        if held.withLock({ $0.host == request.host }) {
            await withCheckedContinuation { check in held.withLock { $0.check = check } }
        }
        if silenced.withLock({ $0 }) {
            try await Task.sleep(for: .seconds(86_400))
        }
        return MeasurementResult(targetID: request.id, timestamp: Date(), latency: 4, isReachable: true, errorMessage: nil)
    }
}

/// The real Data page over a seeded store, pressed the way an assistive client presses it.
@MainActor
private final class Page {
    let hosted = HostedWindow()
    let container: ModelContainer
    /// Monitoring over the context the page deletes from, as in the app.
    let session: MonitoringSession
    let ruleStore: AlertRuleStore
    let defaults: UserDefaults
    private let folder: URL
    let stub = AnsweringService()
    private let suite = "ClearAllDataTests-\(UUID().uuidString)"

    init(in folder: URL, measurements: Int, unattached: Int) throws {
        // Clear empties the app's health history: go no further unless that is the test host's throwaway file.
        try #require(HistoryFileLocation.current.directory.lastPathComponent == "netmonitor-history-\(getpid())")
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let launch = try MacPersistence.makeOutcome(storeURL: folder.appending(path: "rows.store"), inMemory: false)
        try #require(!launch.isDegraded)
        container = launch.store

        let seed = ModelContext(container)
        let target = NetworkTarget(name: "Gateway", host: "192.168.77.1", targetProtocol: .icmp)
        seed.insert(target)
        for _ in 0..<measurements {
            let measurement = TargetMeasurement(latency: 4, isReachable: true)
            measurement.target = target
            seed.insert(measurement)
        }
        for _ in 0..<unattached {
            seed.insert(TargetMeasurement(latency: 4, isReachable: true))
        }
        seed.insert(LocalDevice(ipAddress: "192.168.77.40", macAddress: "02:00:00:77:00:40"))
        seed.insert(SessionRecord())
        seed.insert(ConnectivityRecord(profileID: UUID(), isOnline: true))
        try seed.save()

        defaults = try #require(UserDefaults(suiteName: suite))
        session = MonitoringSession(
            modelContext: container.mainContext, anyHTTPService: stub, anyICMPService: stub, anyTCPService: stub, defaults: defaults
        )
        ruleStore = AlertRuleStore(defaults: defaults)
        for key in Self.keys {
            defaults.set(Data(), forKey: key)
        }
        #expect(try left() == Left(targets: 1, measurements: measurements + unattached, devices: 1, sessions: 1, connectivity: 1))

        // SwiftUI answers an assistive client's press only once one has asked, as in the other page tests.
        HostedWindow.readTextAsAccessibility(true)
        show(DataSettingsView(defaults: defaults, findRouter: { "192.0.2.1" }))
    }

    func show(_ view: some View, in window: HostedWindow? = nil) {
        (window ?? hosted).showReleasingContentOnClose(
            view.environment(session).environment(ruleStore).modelContainer(container).defaultAppStorage(defaults)
        )
    }

    /// The page of a saved network the Mac isn't on, and the scanner it reads; nothing scans.
    func showAnotherNetwork(in window: HostedWindow? = nil) throws -> DeviceDiscoveryCoordinator {
        let profiles = NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [madeUpNetwork(on: "en0")] })
        let discovery = DeviceDiscoveryCoordinator(
            modelContext: container.mainContext, bonjourScanner: BonjourDiscoveryService(), networkProfileManager: profiles,
            scanHistory: .forTesting(), dispatcher: DeviceEventDispatcher(), gatewayIP: { nil }
        )
        let office = try #require(profiles.addProfile(gateway: "198.51.100.1", subnet: "198.51.100.0/24", name: "Office"))
        show(NetworkDetailView(profile: .constant(office)).environment(profiles).environment(discovery), in: window)
        return discovery
    }

    /// Silences the checks, then stops monitoring and waits for its tasks. Not stopped when the sessions'
    /// table is gone: saving the stop would take the test host down, and the store then stays held.
    func close() async {
        silenceChecks()
        if (try? ModelContext(container).fetchCount(FetchDescriptor<SessionRecord>())) != nil {
            await session.stopMonitoringAndWait()
        }
        HostedWindow.readTextAsAccessibility(false)
        hosted.close()
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    /// The defaults Clear removes: scan history, suggestions and the old change registry.
    private static let keys = [ScanHistory.storageKey, "netmonitor.deviceSuggestions", "deviceChangeRegistry", "scanScheduler_baseline"]

    var keptOutsideTheStore: [String] {
        Self.keys.filter { UserDefaults(suiteName: suite)?.object(forKey: $0) != nil }
    }

    func silenceChecks() {
        stub.silenced.withLock { $0 = true }
    }

    func startMonitoring() async throws {
        session.startMonitoring()
        try await HostedWindow.waitUntil("a check has been recorded") { !session.recentLatencies.isEmpty }
    }

    /// Presses "Clear All Data…", then "Clear" in its question.
    func clear() async throws {
        try await askToClear()
        try confirmClear()
    }

    func confirmClear() throws {
        try #require(hosted.pressInDialog("Clear"))
    }

    func askToClear() async throws {
        try await HostedWindow.waitUntil("the button is on screen") { hosted.element("settings_button_clearData") != nil }
        let button = try #require(hosted.element("settings_button_clearData"))
        // The action answers with a Bool, which `perform(_:)` can't return.
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        let selector = NSSelectorFromString("accessibilityPerformPress")
        let action = try #require(button.method(for: selector))
        _ = unsafeBitCast(action, to: Press.self)(button, selector)
        try await HostedWindow.waitUntil("the question is up") { hosted.window.attachedSheet != nil }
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

    /// This window, or the dialog over it, as a PNG in the test's temporary directory.
    func picture(_ name: String, of page: HostedWindow? = nil) {
        guard let frame = (page?.window ?? hosted.window.attachedSheet ?? hosted.window).contentView?.superview,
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
