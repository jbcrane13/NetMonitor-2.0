import AppKit
import NetMonitorCore
import SwiftData
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// Settings > Data > "Export Data to CSV…" (#948): what the file holds, and the real page around it,
/// on the app's schema in a file in a temporary folder.
@Suite("Mac data export (#948)", .serialized)
@MainActor
struct DataExportTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    // MARK: - The file

    @Test func theFileHoldsADeviceATargetAndAMeasurement() async throws {
        try await withStore { store in
            let context = ModelContext(store.container)
            let target = NetworkTarget(name: "=Gate, \"way\"", host: "192.168.77.1", targetProtocol: .icmp)
            context.insert(target)
            let measurement = TargetMeasurement(timestamp: start, latency: 4.5, isReachable: true, errorMessage: "late,\r\nvery")
            measurement.target = target
            context.insert(measurement)
            context.insert(LocalDevice(
                ipAddress: "192.168.77.40", macAddress: "02:00:00:77:00:40", customName: "=Den, \"TV\"", notes: "top\r\nshelf"
            ))
            try context.save()

            let file = try await store.export()

            let blocks = ["id,ipAddress,", "\nid,name,host,", "\ntargetID,targetName,"]
            #expect(blocks.allSatisfy { file.contains($0) })
            #expect(file.contains(",addresses,notes\n"))
            #expect(file.contains("\"'=Den, \"\"TV\"\"\""))
            #expect(file.contains(",192.168.77.40,\"top\r\nshelf\"\n"))
            #expect(file.contains("\(target.id),\"'=Gate, \"\"way\"\"\",192.168.77.1,,icmp,"))
            #expect(file.contains("\(target.id),\"'=Gate, \"\"way\"\"\",1970-01-12T13:46:40Z,4.5,true,\"late,\r\nvery\"\n"))
        }
    }

    @Test func aGroupKeepsBothInterfacesNotes() async throws {
        try await withStore { store in
            let context = store.container.mainContext
            let wired = LocalDevice(ipAddress: "192.168.77.60", macAddress: "02:00:00:77:00:60", notes: "Wired port")
            let wifi = LocalDevice(ipAddress: "192.168.77.13", macAddress: "02:00:00:77:00:13", notes: "Wi-Fi")
            wired.lastSeen = start
            wifi.lastSeen = start + 60
            context.insert(wired)
            context.insert(wifi)
            try context.save()
            _ = try DeviceGroupWriter(container: store.container).group([wired.id, wifi.id], primary: wired.id, source: .user)

            let file = try await store.export()

            #expect(file.contains(",\"192.168.77.13: Wi-Fi\n192.168.77.60: Wired port\"\n"))
        }
    }

    /// Rows on a window's edge, on both sides of a long gap and dated ahead of the clock.
    @Test func everyMeasurementIsWrittenOnce() async throws {
        try await withStore { store in
            let context = ModelContext(store.container)
            let target = NetworkTarget(name: "Gateway", host: "192.168.77.1", targetProtocol: .icmp)
            context.insert(target)
            let window = DataExporter.window
            let offsets: [TimeInterval] = [0, window - 1, window, window, 2 * window, 400 * 86400, 400 * 86400 + window, 4_000_000_000]
            for (number, offset) in offsets.enumerated() {
                let measurement = TargetMeasurement(timestamp: start + offset, latency: Double(number), isReachable: true)
                measurement.target = target
                context.insert(measurement)
            }
            try context.save()

            let file = try await store.export()

            let block = try #require(file.components(separatedBy: "errorMessage\n").last)
            let written = block.split(separator: "\n").compactMap { Double($0.split(separator: ",", omittingEmptySubsequences: false)[3]) }
            #expect(written.sorted() == offsets.indices.map(Double.init))
        }
    }

    /// 500,000 rows inside one window, 3,000 to a timestamp, so ties cross the batch boundaries.
    @Test func aDenseWindowIsWrittenOnceWithinTheMemoryLimit() async throws {
        try await withStore { store in
            try store.addTarget()
            let context = store.container.mainContext
            let target = try #require(context.fetch(FetchDescriptor<NetworkTarget>()).first)
            let measurement = TargetMeasurement(timestamp: start, latency: 0, isReachable: true)
            measurement.target = target
            context.insert(measurement)
            try context.save()
            // What only the first export costs stays out of the measurement.
            try await DataExporter.export(store.container, to: store.folder.appending(path: "warmup.csv"))
            // Copy that row by SQL to seed the large export outside the measurement.
            try store.sql("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 499999)
            INSERT INTO ZTARGETMEASUREMENT (Z_PK, Z_ENT, Z_OPT, ZTARGET, ZISREACHABLE, ZTIMESTAMP, ZLATENCY, ZID)
            SELECT m.Z_PK + n.i, m.Z_ENT, 1, m.ZTARGET, 1, m.ZTIMESTAMP + n.i / 3000, n.i, randomblob(16)
            FROM n, ZTARGETMEASUREMENT m;
            """)
            let destination = store.folder.appending(path: "dense.csv")

            let rise = try await PeakMemory.rise { try await DataExporter.export(store.container, to: destination) }

            let file = try String(contentsOf: destination, encoding: .utf8)
            let block = try #require(file.components(separatedBy: "errorMessage\n").last)
            let written = block.split(separator: "\n").compactMap { Double($0.split(separator: ",", omittingEmptySubsequences: false)[3]) }
            #expect(written.count == 500_000)
            #expect(Set(written).count == 500_000)
            print("DENSE memory rise \(rise) MB")
            // The batched export reads about 20 MB here (83 MB once); one that loads every row at once, about 760 MB.
            #expect(rise < 300)
        }
    }

    /// 18,000 rows on one timestamp, more than a batch holds, after 4,000 rows and before 1,000: the
    /// first batch ends inside them, the second is all theirs.
    @Test func moreRowsOnOneTimestampThanABatchHoldsAreWrittenOnce() async throws {
        #expect(DataExporter.batchSize == 10_000)
        try await withStore { store in
            try store.addTarget()
            let context = store.container.mainContext
            let target = try #require(context.fetch(FetchDescriptor<NetworkTarget>()).first)
            let measurement = TargetMeasurement(timestamp: start, latency: 0, isReachable: true)
            measurement.target = target
            context.insert(measurement)
            try context.save()
            try store.sql("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 22999)
            INSERT INTO ZTARGETMEASUREMENT (Z_PK, Z_ENT, Z_OPT, ZTARGET, ZISREACHABLE, ZTIMESTAMP, ZLATENCY, ZID)
            SELECT m.Z_PK + n.i, m.Z_ENT, 1, m.ZTARGET, 1, m.ZTIMESTAMP + (n.i >= 4000) + (n.i >= 22000), n.i, randomblob(16)
            FROM n, ZTARGETMEASUREMENT m;
            """)

            let file = try await store.export()

            let block = try #require(file.components(separatedBy: "errorMessage\n").last)
            let written = block.split(separator: "\n").compactMap { Double($0.split(separator: ",", omittingEmptySubsequences: false)[3]) }
            #expect(written.count == 23000)
            #expect(Set(written).count == 23000)
        }
    }

    // MARK: - Deletes during an export

    /// The export reads window by window, so the history it hasn't reached must stay.
    @Test func thePruneKeepsOldRowsUntilTheExportEnds() async throws {
        try await withStore { store in
            let suite = "DataExportTests-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
            try store.addTarget()
            let context = store.container.mainContext
            let target = try #require(context.fetch(FetchDescriptor<NetworkTarget>()).first)
            let measurement = TargetMeasurement(timestamp: start, latency: 4, isReachable: true)
            measurement.target = target
            context.insert(measurement)
            try context.save()
            let session = MonitoringSession(modelContext: context, defaults: defaults)
            let status = DataExportStatus()
            let kept = { try context.fetchCount(FetchDescriptor<TargetMeasurement>()) }

            status.isRunning = true
            session.pruneOldMeasurements(eventService: NetworkEventService(), exportStatus: status)
            #expect(try kept() == 1)

            status.isRunning = false
            session.pruneOldMeasurements(eventService: NetworkEventService(), exportStatus: status)
            #expect(try kept() == 0)
        }
    }

    /// The Data page is in the main window and in the Settings window: Clear's question can be open in
    /// one while an export starts in the other.
    @Test func clearConfirmedDuringAnExportDeletesNothing() async throws {
        try await withStore { store in
            try store.addTarget()
            try store.container.mainContext.save()
            // A clear that goes through also resets scan history and suggestions in the app's defaults.
            let domain = try #require(Bundle.main.bundleIdentifier)
            let defaults = UserDefaults.standard.persistentDomain(forName: domain)
            defer { UserDefaults.standard.setPersistentDomain(defaults ?? [:], forName: domain) }
            let page = store.showPage { DataSettingsView(status: $0, storeIsDegraded: false) }
            try await page.press("settings_button_clearData")
            try await HostedWindow.waitUntil("Clear's question is up") { page.hosted.window.attachedSheet != nil }

            page.status.isRunning = true
            defer { page.status.isRunning = false }
            try #require(page.hosted.pressInDialog("Clear"))
            try await HostedWindow.waitUntil("the question is gone") { page.hosted.window.attachedSheet == nil }
            try await Task.sleep(for: .seconds(1))

            #expect(try ModelContext(store.container).fetchCount(FetchDescriptor<NetworkTarget>()) == 1)
        }
    }

    /// Devices are deleted on the main actor, so the export reads them there: while the test holds it,
    /// no device has been read, and one deleted then is simply not in the file.
    @Test func devicesAreReadWhereTheyAreDeleted() async throws {
        try await withStore { store in
            let context = store.container.mainContext
            let device = LocalDevice(ipAddress: "192.168.77.40", macAddress: "02:00:00:77:00:40", notes: "gone before the read")
            context.insert(device)
            try context.save()
            let destination = store.folder.appending(path: "export.csv")

            // Structured work is joined even if a setup or readiness assertion throws.
            let container = store.container
            async let export: Void = DataExporter.export(container, to: destination)
            usleep(1_000_000)
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            context.delete(device)
            try context.save()
            try await export

            #expect(try !String(contentsOf: destination, encoding: .utf8).contains("gone before the read"))
        }
    }

    /// "Monitor" in a device's details adds a target while an export runs in the Settings window.
    @Test func aTargetAddedMidExportLeavesNoRowWithoutItsTarget() async throws {
        try await withStore { store in
            try store.addTarget()
            let context = store.container.mainContext
            let target = try #require(context.fetch(FetchDescriptor<NetworkTarget>()).first)
            let measurement = TargetMeasurement(timestamp: start, latency: 0, isReachable: true)
            measurement.target = target
            context.insert(measurement)
            try context.save()
            // Enough rows that the export is still writing them when the new target arrives.
            try store.sql("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 99999)
            INSERT INTO ZTARGETMEASUREMENT (Z_PK, Z_ENT, Z_OPT, ZTARGET, ZISREACHABLE, ZTIMESTAMP, ZLATENCY, ZID)
            SELECT m.Z_PK + n.i, m.Z_ENT, 1, m.ZTARGET, 1, m.ZTIMESTAMP + n.i, n.i, randomblob(16)
            FROM n, ZTARGETMEASUREMENT m;
            UPDATE Z_PRIMARYKEY SET Z_MAX = 100000 WHERE Z_NAME = 'TargetMeasurement';
            """)
            let destination = store.folder.appending(path: "export.csv")

            // Structured work is joined even if a setup or readiness assertion throws.
            let container = store.container
            async let export: Void = DataExporter.export(container, to: destination)
            try await HostedWindow.waitUntil("measurements are being written") { !store.leftovers().isEmpty }
            try await HostedWindow.waitUntil("the target section is written") { store.temporaryExportHolds("targetID,targetName,") }
            let late = NetworkTarget(name: "Late", host: "192.168.77.2", targetProtocol: .icmp)
            context.insert(late)
            let lateMeasurement = TargetMeasurement(timestamp: start + 200_000, latency: 7, isReachable: true)
            lateMeasurement.target = late
            context.insert(lateMeasurement)
            try context.save()
            #expect(!FileManager.default.fileExists(atPath: destination.path), "the export ended before the target was added")
            try await export

            let file = try String(contentsOf: destination, encoding: .utf8)
            let targets = try #require(file.components(separatedBy: "\nid,name,").last?.components(separatedBy: "\ntargetID,").first)
            let listed = Set(targets.split(separator: "\n").dropFirst().compactMap { $0.split(separator: ",").first })
            let block = try #require(file.components(separatedBy: "errorMessage\n").last)
            let used = Set(block.split(separator: "\n").compactMap { $0.split(separator: ",").first })
            #expect(used.subtracting(listed).isEmpty)
            #expect(listed.count == 1)
        }
    }

    // MARK: - The page

    @Test func theButtonSavesTheFileWhereThePanelSays() async throws {
        try await withStore { store in
            try store.addTarget()
            let destination = store.folder.appending(path: "chosen.csv")
            let page = store.showPage { DataSettingsView(status: $0, storeIsDegraded: false, chooseSaveURL: { _ in destination }) }

            try await page.press("settings_button_export")
            try await HostedWindow.waitUntil("the export ended") { !page.status.isRunning && page.exists(destination) }

            #expect(try String(contentsOf: destination, encoding: .utf8).contains("\(store.targetName),192.168.77.1"))
            #expect(!page.status.failed)
            #expect(store.leftovers().isEmpty)
        }
    }

    @Test func aFolderThatCannotBeWrittenShowsAnErrorAndKeepsTheOldFile() async throws {
        try await withStore { store in
            let locked = store.folder.appending(path: "locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            let destination = locked.appending(path: "old.csv")
            try Data("old".utf8).write(to: destination)
            try store.addTarget()
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
            let page = store.showPage { DataSettingsView(status: $0, storeIsDegraded: false, chooseSaveURL: { _ in destination }) }

            try await page.press("settings_button_export")
            try await page.waitForError()

            page.picture("948-export-error")
            #expect(try String(contentsOf: destination, encoding: .utf8) == "old")
            #expect(store.leftovers().isEmpty)
        }
    }

    @Test func aStoreThatCannotBeReadShowsAnErrorAndSavesNothing() async throws {
        try await withStore { store in
            try store.breakMeasurements()
            let destination = store.folder.appending(path: "chosen.csv")
            let page = store.showPage { DataSettingsView(status: $0, storeIsDegraded: false, chooseSaveURL: { _ in destination }) }

            try await page.press("settings_button_export")
            try await page.waitForError()

            #expect(!page.exists(destination))
        }
    }

    @Test func aSaveThatFailsShowsAnErrorAndSavesNothing() async throws {
        try await withStore { store in
            // A table the export never reads: only the save before it can fail.
            try store.drop("ZSESSIONRECORD")
            let destination = store.folder.appending(path: "chosen.csv")
            let page = store.showPage { DataSettingsView(status: $0, storeIsDegraded: false, chooseSaveURL: { _ in destination }) }
            try await HostedWindow.waitUntil("the button is on screen") { page.control("settings_button_export") != nil }

            store.container.mainContext.insert(SessionRecord())
            try await page.press("settings_button_export")
            try await page.waitForError()

            #expect(!page.exists(destination))
        }
    }

    @Test func aStoreThatDidNotOpenShowsAnErrorAndAsksNothing() async throws {
        try await withStore { store in
            var asked = 0
            let page = store.showPage {
                DataSettingsView(status: $0, storeIsDegraded: true, chooseSaveURL: { _ in
                    asked += 1
                    return nil
                })
            }

            try await page.press("settings_button_export")
            try await page.waitForError()

            #expect(asked == 0)
        }
    }

    /// Settings builds the Data page anew on every tab change.
    @Test func leavingTheTabAndComingBackKeepsClearOffAndShowsTheFailure() async throws {
        try await withStore { store in
            let gate = Gate()
            defer { gate.fail() }
            let destination = store.folder.appending(path: "chosen.csv")
            let page = store.showPage { status in
                SettingsView(dataPage: DataSettingsView(
                    status: status, storeIsDegraded: false, chooseSaveURL: { _ in destination },
                    writeExport: { _, _ in try await gate.wait() }
                ))
            }
            try await HostedWindow.waitUntil("the sidebar is drawn") { page.sidebar != nil }
            try page.select(.data)
            try await page.press("settings_button_export")
            try await HostedWindow.waitUntil("the export is running") { gate.isWaiting }

            try page.select(.general)
            try await HostedWindow.waitUntil("the Data page is gone") { page.control("settings_button_export") == nil }
            try page.select(.data)
            try await HostedWindow.waitUntil("the Data page is back") { page.control("settings_button_export") != nil }
            try await HostedWindow.waitUntil("Clear and Export are off") {
                !page.isEnabled("settings_button_clearData") && !page.isEnabled("settings_button_export")
            }
            page.picture("948-exporting")

            try page.select(.general)
            try await HostedWindow.waitUntil("the Data page is gone") { page.control("settings_button_export") == nil }
            gate.fail()
            try await HostedWindow.waitUntil("the export failed") { page.status.failed }
            try page.select(.data)

            try await page.waitForError()
            try await HostedWindow.waitUntil("Clear is on again") { page.isEnabled("settings_button_clearData") }
        }
    }
}

/// Ends the test's use of the store before its SQLite files and sidecars are removed.
@MainActor
private func withStore(_ body: (Store) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "DataExportTests-\(UUID().uuidString)")
    weak var held: ModelContainer?
    let result: Result<Void, any Error>
    do {
        let store = try Store(in: folder)
        held = store.container
        do {
            try await body(store)
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await store.closePage()
    }
    for _ in 0..<100 where held != nil {
        try? await Task.sleep(for: .milliseconds(20))
    }
    if held == nil {
        try? FileManager.default.removeItem(at: folder)
    } else {
        Issue.record("Export test still holds its store; keeping \(folder.lastPathComponent)")
    }
    try result.get()
}

/// The most the process's live malloc memory grew while `work` ran, in megabytes, sampled from a thread of its own.
/// Not the page footprint: that depends on how much freed memory earlier tests left for `work` to reuse (#995).
private final class PeakMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private var running = true

    @MainActor
    static func rise(_ work: () async throws -> Void) async throws -> Int {
        let base = heapInUse()
        let sampler = PeakMemory()
        Thread.detachNewThread { sampler.sample() }
        defer { sampler.lock.withLock { sampler.running = false } }
        try await work()
        return Int((sampler.lock.withLock { max(sampler.peak, base) } - base) / 1_048_576)
    }

    private func sample() {
        while lock.withLock({ running }) {
            let now = Self.heapInUse()
            lock.withLock { peak = max(peak, now) }
            usleep(5000)
        }
    }

    private static func heapInUse() -> UInt64 {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return UInt64(statistics.size_in_use)
    }
}

/// Holds an export open until the test fails it.
@MainActor
private final class Gate {
    private var continuation: CheckedContinuation<Void, any Error>?
    private var failed = false
    var isWaiting: Bool { continuation != nil }

    func wait() async throws {
        guard !failed else { throw CocoaError(.fileWriteUnknown) }
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func fail() {
        failed = true
        continuation?.resume(throwing: CocoaError(.fileWriteUnknown))
        continuation = nil
    }
}

@MainActor
private final class Store {
    let folder: URL
    let container: ModelContainer
    private var page: Page?

    init(in folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let launch = try MacPersistence.makeOutcome(storeURL: folder.appending(path: "rows.store"), inMemory: false)
        try #require(!launch.isDegraded)
        container = launch.store
    }

    func showPage(_ view: (DataExportStatus) -> some View) -> Page {
        let page = Page(self, view)
        self.page = page
        return page
    }

    func closePage() async {
        await page?.close()
        page = nil
    }

    /// A name no other store has.
    var targetName: String { "Gateway \(folder.lastPathComponent)" }

    func addTarget() throws {
        container.mainContext.insert(NetworkTarget(name: targetName, host: "192.168.77.1", targetProtocol: .icmp))
    }

    func breakMeasurements() throws {
        try drop("ZTARGETMEASUREMENT")
    }

    func drop(_ table: String) throws {
        try sql("DROP TABLE \(table);")
    }

    func sql(_ statements: String) throws {
        let breaking = Process()
        breaking.executableURL = URL(filePath: "/usr/bin/sqlite3")
        breaking.arguments = [folder.appending(path: "rows.store").path, statements]
        try breaking.run()
        breaking.waitUntilExit()
        try #require(breaking.terminationStatus == 0)
    }

    func export() async throws -> String {
        let destination = folder.appending(path: "export.csv")
        try await DataExporter.export(container, to: destination)
        return try String(contentsOf: destination, encoding: .utf8)
    }

    func temporaryExportHolds(_ text: String) -> Bool {
        leftovers().contains { name in
            let file = FileManager.default.temporaryDirectory.appending(path: name)
            return (try? String(contentsOf: file, encoding: .utf8))?.contains(text) == true
        }
    }

    /// Temporary export files holding this store's target; the folder is shared with other processes.
    func leftovers() -> [String] {
        let temporary = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temporary.path)) ?? []
        return names.filter { name in
            name.hasPrefix("netmonitor-export-")
                && (try? String(contentsOf: temporary.appending(path: name), encoding: .utf8))?.contains(targetName) == true
        }
    }
}

/// A real page in a hosted window, pressed the way an assistive client presses it.
@MainActor
private final class Page {
    let hosted = HostedWindow()
    let status = DataExportStatus()
    /// The pages' settings, apart from the app's own.
    private let suite = "DataExportTests-\(UUID().uuidString)"

    init(_ store: Store, _ view: (DataExportStatus) -> some View) {
        Self.readAsAssistiveClient(true)
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        hosted.show(view(status).modelContainer(store.container).defaultAppStorage(defaults))
    }

    func close() async {
        try? await HostedWindow.waitUntil("the export has drained during teardown") { !status.isRunning }
        Self.readAsAssistiveClient(false)
        hosted.close()
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func control(_ identifier: String) -> NSObject? {
        var queue: [Any] = [hosted.window]
        var visited = Set<ObjectIdentifier>()
        while let next = queue.popLast() {
            guard let object = next as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { continue }
            func value(_ name: String) -> Any? {
                let selector = NSSelectorFromString(name)
                return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
            }
            if value("accessibilityIdentifier") as? String == identifier {
                return object
            }
            queue += value("accessibilityChildren") as? [Any] ?? []
            queue += (object as? NSView)?.subviews ?? []
        }
        return nil
    }

    func isEnabled(_ identifier: String) -> Bool {
        control(identifier).map { boolean($0, "isAccessibilityEnabled") } ?? false
    }

    func press(_ identifier: String) async throws {
        try await HostedWindow.waitUntil("the button is on screen") { control(identifier) != nil }
        let button = try #require(control(identifier))
        _ = boolean(button, "accessibilityPerformPress")
    }

    /// These answer with a Bool, which `perform(_:)` can't return.
    private func boolean(_ element: NSObject, _ name: String) -> Bool {
        typealias Answer = @convention(c) (NSObject, Selector) -> Bool
        let selector = NSSelectorFromString(name)
        guard element.responds(to: selector), let method = element.method(for: selector) else { return false }
        return unsafeBitCast(method, to: Answer.self)(element, selector)
    }

    var sidebar: NSTableView? {
        func find(_ view: NSView) -> NSTableView? {
            view as? NSTableView ?? view.subviews.lazy.compactMap(find).first
        }
        return hosted.window.contentView.flatMap(find)
    }

    /// Picks a tab in the Settings sidebar.
    func select(_ tab: SettingsTab) throws {
        let sidebar = try #require(sidebar)
        let row = try #require(SettingsTab.allCases.firstIndex(of: tab))
        sidebar.selectRowIndexes([row], byExtendingSelection: false)
    }

    func waitForError() async throws {
        try await HostedWindow.waitUntil("the error is on screen") { hosted.dialogTexts.contains("Couldn't Export the Data") }
    }

    /// This window alone, with any dialog over it, as a PNG in the test's temporary directory.
    func picture(_ name: String) {
        for (suffix, window) in [("", hosted.window), ("-dialog", hosted.window.attachedSheet)] {
            guard let frame = window?.contentView?.superview, let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
            else { continue }
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            // A dialog draws no background of its own here, and its light text would vanish on white.
            let backed = NSImage(size: frame.bounds.size, flipped: false) { rect in
                NSColor(white: 0.15, alpha: 1).setFill()
                rect.fill()
                return bitmap.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            let url = FileManager.default.temporaryDirectory.appending(path: "\(name)\(suffix).png")
            try? backed.tiffRepresentation.flatMap(NSBitmapImageRep.init)?.representation(using: .png, properties: [:])?.write(to: url)
            print("PICTURE \(url.path)")
        }
    }

    private static func readAsAssistiveClient(_ on: Bool) {
        NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: on as NSNumber, with: "AXEnhancedUserInterface"
        )
    }
}
