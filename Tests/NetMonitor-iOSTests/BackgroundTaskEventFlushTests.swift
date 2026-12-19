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

    func makeService(_ steps: Steps) -> BackgroundTaskService {
        // Never registered, so nothing reaches BGTaskScheduler (#309).
        BackgroundTaskService(
            registerTask: { _, _, _ in false }, submitTask: { _ in }, cancelTask: { _ in },
            flushEvents: { steps.append("flush") }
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
        let steps = await expire { service, task in await service.handleRefreshTask(task) }
        #expect(savedThenCompleted(steps), "\(steps)")
    }

    @Test func theSyncTaskSavesEventsBeforeItCompletesOnExpiry() async {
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
/// detecting the gateway, fetching the public IP or probing anything.
///
/// Every network call these handlers make is awaited work that runs off the main actor: the
/// gateway's ICMP ping, the ipify/ipapi.co public-IP fetch, the monitoring-target probes and the
/// health sample. A handler that reaches any of them suspends, and main-actor work queued at the
/// expiry then runs before the handler returns. So a handler that returns with that work still
/// queued made none of those calls. Before the expiry flag was set synchronously, the flag was
/// set only by that queued work, so the handler always went on to gateway detection.
@MainActor
struct BackgroundTaskExpiryBeforeGatewayTests {
    typealias Steps = BackgroundTaskEventFlushTests.Steps

    /// A system task stand-in that expires as soon as the handler sets its expiration handler, and
    /// then queues a main-actor marker: the marker runs only if the handler suspends.
    final class ExpiringTask: BackgroundTaskHandle, @unchecked Sendable {
        let steps: Steps
        var expirationHandler: (() -> Void)? {
            didSet {
                guard let expirationHandler else { return }
                expirationHandler()
                Task { @MainActor [steps] in steps.append("main actor ran") }
            }
        }

        init(steps: Steps) {
            self.steps = steps
        }

        func setTaskCompleted(success: Bool) {
            steps.append("complete(\(success))")
        }
    }

    /// Runs `handle` with a task that expires at once and returns the steps recorded by the time
    /// the handler returns, before anything else on the main actor can run.
    func expire(_ handle: @MainActor (BackgroundTaskService, ExpiringTask) async -> Void) async -> [String] {
        let steps = Steps()
        // Never registered, so nothing reaches BGTaskScheduler (#309).
        let service = BackgroundTaskService(
            registerTask: { _, _, _ in false }, submitTask: { _ in }, cancelTask: { _ in },
            flushEvents: { steps.append("flush") }
        )
        await handle(service, ExpiringTask(steps: steps))
        return steps.all
    }

    @Test("A refresh task expired before gateway detection completes without suspending for a network call")
    func refreshTaskExpiredBeforeGatewayDetectionMakesNoNetworkCall() async {
        let steps = await expire { service, task in await service.handleRefreshTask(task) }
        #expect(steps == ["flush", "complete(false)"], "the handler suspended after expiry: \(steps)")
    }

    @Test("A sync task expired before gateway detection completes without suspending for a network call")
    func syncTaskExpiredBeforeGatewayDetectionMakesNoNetworkCall() async {
        let steps = await expire { service, task in await service.handleSyncTask(task) }
        #expect(steps == ["flush", "complete(false)"], "the handler suspended after expiry: \(steps)")
    }
}
