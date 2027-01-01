import Foundation
import NetMonitorCore
import Testing
@testable import NetMonitor_iOS

/// #517: a background task saves the events it logged before it completes. iOS can suspend the
/// app as soon as the task completes, before the event store's 1 s write debounce fires.
@MainActor
struct BackgroundTaskEventFlushTests {
    @Test func aTaskSavesItsEventsBeforeItCompletes() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("BackgroundTaskEventFlushTests-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        // The app's store: file-backed, with the app's 1 s write debounce.
        let events = NetworkEventService(fileURL: fileURL)
        let service = BackgroundTaskService(registerTask: { _, _, _ in false }, flushEvents: { events.flush() })
        events.log(type: .scanComplete, title: "Scan Complete — 3 devices found", details: nil, severity: .info)

        var savedWhenCompleted: [String]?
        var completedWith: Bool?
        service.finish(success: true) { success in
            completedWith = success
            // What a relaunch after iOS ends the suspended app would load.
            savedWhenCompleted = NetworkEventService(fileURL: fileURL).events.map(\.title)
        }

        #expect(completedWith == true)
        #expect(savedWhenCompleted == ["Scan Complete — 3 devices found"])
    }

    // MARK: - Every handler ends through the flush

    /// The order the flush and the task's completion happen in.
    final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [String] = []
        var all: [String] { lock.withLock { recorded } }
        func append(_ step: String) { lock.withLock { recorded.append(step) } }
    }

    /// A system task stand-in that iOS expires as soon as the handler sets its expiration handler,
    /// so the handler stops at its first cancellation check.
    final class ExpiringTask: BackgroundTaskHandle, @unchecked Sendable {
        let steps: Steps
        var expirationHandler: (() -> Void)? {
            didSet { expirationHandler?() }
        }

        init(steps: Steps) {
            self.steps = steps
        }

        func setTaskCompleted(success: Bool) {
            steps.append("complete(\(success))")
        }
    }

    func makeService(_ steps: Steps, gateway: MockGatewayService = MockGatewayService()) -> BackgroundTaskService {
        // Never registered, so nothing reaches BGTaskScheduler (#309).
        BackgroundTaskService(
            registerTask: { _, _, _ in false }, submitTask: { _ in }, cancelTask: { _ in },
            flushEvents: { steps.append("flush") }, makeGatewayService: { gateway }
        )
    }

    /// Runs `handle` with a task that expires at once, waits for it to end, and returns the steps.
    func expire(_ handle: @escaping @MainActor (BackgroundTaskService, ExpiringTask) async -> Void) async -> [String] {
        let steps = Steps()
        let service = makeService(steps)
        let task = ExpiringTask(steps: steps)
        await handle(service, task)
        return steps.all
    }

    /// The flush, then one completion. Whether the expiry or the handler's own end completes the
    /// task depends on whether the handler suspends before it ends; both go through `complete`.
    func savedThenCompleted(_ steps: [String]) -> Bool {
        steps.count == 2 && steps[0] == "flush" && steps[1].hasPrefix("complete(")
    }

    @Test func theRefreshTaskSavesEventsBeforeItCompletesOnExpiry() async {
        let original = switchBackgroundRefresh(on: true)
        defer { restoreDefault(.standard, key: AppSettings.Keys.backgroundRefreshEnabled, to: original) }
        let steps = await expire { service, task in await service.handleRefreshTask(task) }
        #expect(savedThenCompleted(steps), "\(steps)")
    }

    @Test func theSyncTaskSavesEventsBeforeItCompletesOnExpiry() async {
        let original = switchBackgroundRefresh(on: true)
        defer { restoreDefault(.standard, key: AppSettings.Keys.backgroundRefreshEnabled, to: original) }
        let steps = await expire { service, task in await service.handleSyncTask(task) }
        #expect(savedThenCompleted(steps), "\(steps)")
    }

    @Test func theScanTaskSavesEventsBeforeItCompletesOnExpiry() async {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: "scheduledScan_enabled")
        defer { restoreDefault(defaults, key: "scheduledScan_enabled", to: original) }
        defaults.set(true, forKey: "scheduledScan_enabled")

        let steps = await expire { service, task in await service.handleScheduledNetworkScanTask(task) }
        #expect(savedThenCompleted(steps), "\(steps)")
    }

    @Test func theScanTaskTurnedOffSavesEventsBeforeItCompletes() async {
        let defaults = UserDefaults.standard
        let original = defaults.object(forKey: "scheduledScan_enabled")
        defer { restoreDefault(defaults, key: "scheduledScan_enabled", to: original) }
        defaults.set(false, forKey: "scheduledScan_enabled")

        let steps = await expire { service, task in await service.handleScheduledNetworkScanTask(task) }
        #expect(steps == ["flush", "complete(true)"])
    }
}

/// #753 (F1): a refresh or sync task that iOS expires before gateway detection stops there, without
/// detecting the gateway. The public-IP fetch and the probes come after it.
@MainActor
struct BackgroundTaskExpiryBeforeGatewayTests {
    /// Runs `handle` with a task that expires at once and checks it ended without detecting the gateway.
    func expectNoGatewayDetection(_ handle: @MainActor (BackgroundTaskService, BackgroundTaskEventFlushTests.ExpiringTask) async -> Void) async {
        let steps = BackgroundTaskEventFlushTests.Steps()
        let gateway = MockGatewayService()
        let service = BackgroundTaskEventFlushTests().makeService(steps, gateway: gateway)
        await handle(service, BackgroundTaskEventFlushTests.ExpiringTask(steps: steps))
        #expect(gateway.detectCallCount == 0, "the handler went on to gateway detection after expiry")
        #expect(steps.all == ["flush", "complete(false)"], "\(steps.all)")
    }

    @Test("A refresh task expired before gateway detection completes without detecting the gateway")
    func refreshTaskExpiredBeforeGatewayDetectionStopsThere() async {
        let original = switchBackgroundRefresh(on: true)
        defer { restoreDefault(.standard, key: AppSettings.Keys.backgroundRefreshEnabled, to: original) }
        await expectNoGatewayDetection { service, task in await service.handleRefreshTask(task) }
    }

    @Test("A sync task expired before gateway detection completes without detecting the gateway")
    func syncTaskExpiredBeforeGatewayDetectionStopsThere() async {
        let original = switchBackgroundRefresh(on: true)
        defer { restoreDefault(.standard, key: AppSettings.Keys.backgroundRefreshEnabled, to: original) }
        await expectNoGatewayDetection { service, task in await service.handleSyncTask(task) }
    }
}

/// Sets Settings › Monitoring › Background Refresh, which the unit-test host turns off at launch,
/// and returns what to restore.
@MainActor
func switchBackgroundRefresh(on: Bool) -> Any? {
    let original = UserDefaults.standard.object(forKey: AppSettings.Keys.backgroundRefreshEnabled)
    UserDefaults.standard.set(on, forKey: AppSettings.Keys.backgroundRefreshEnabled)
    return original
}

/// #1148: the widget gets a reply time, and the high latency alert a router, only for a router the phone read.
@MainActor
struct BackgroundRouterTimeTests {
    @Test(arguments: [
        (GatewayInfo(ipAddress: "192.0.2.1", latency: 4), "4 ms"),
        (GatewayInfo(ipAddress: "192.0.2.1"), nil),
        (GatewayInfo(ipAddress: "192.0.2.1", latency: 240, isAssumed: true), nil),
        (nil, nil)
    ] as [(GatewayInfo?, String?)])
    func onlyARoutersTimeIsSaved(gateway: GatewayInfo?, saved: String?) throws {
        let suite = "BackgroundRouterTimeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("9 ms", forKey: AppSettings.Keys.widgetGatewayLatency)

        let router = BackgroundTaskService(registerTask: { _, _, _ in false }).saveRouterTime(gateway, to: defaults)

        #expect(defaults.string(forKey: AppSettings.Keys.widgetGatewayLatency) == saved)
        #expect(router == (gateway?.isAssumed == true ? nil : gateway))
    }
}
