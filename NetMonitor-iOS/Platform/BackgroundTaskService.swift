// swiftlint:disable file_length
import Foundation
import NetMonitorCore
import BackgroundTasks
import SwiftData
import NetworkScanKit
import WidgetKit
import Network
import os

/// What a background task handler uses of the system's task: tests drive the handlers with a
/// stand-in (#517).
protocol BackgroundTaskHandle: AnyObject {
    var expirationHandler: (() -> Void)? { get set }
    func setTaskCompleted(success: Bool)
}

extension BGTask: BackgroundTaskHandle {}

/// Manages background task scheduling for periodic network checks
@MainActor
final class BackgroundTaskService {
    typealias TaskRegistration = (String, DispatchQueue?, @escaping (BGTask) -> Void) -> Bool
    typealias TaskSubmission = (BGTaskRequest) throws -> Void
    typealias TaskCancellation = (String) -> Void

    static let shared = BackgroundTaskService()
    nonisolated private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.blakemiller.netmonitor", category: "BackgroundTaskService"
    )

    static let refreshTaskIdentifier = "com.blakemiller.netmonitor.refresh"
    static let syncTaskIdentifier = "com.blakemiller.netmonitor.sync"
    static let scheduledNetworkScanTaskIdentifier = "com.blakemiller.netmonitor.scheduledNetworkScan"

    private let registerTask: TaskRegistration
    private let submitTask: TaskSubmission
    private let cancelTask: TaskCancellation
    private var hasRegisteredTasks = false
    private let notifications: NotificationService
    /// Words alert bodies with the on-device model, or leaves them fixed (#453).
    private let notificationWriter: NotificationTextWriter
    /// Reaches TCP and ICMP targets (#572).
    private let probe: MonitoringTargetProbe
    /// Posts the alerts of every applied reconcile's device events, from `notifyDeviceEvents(from:)` (#619).
    private var deviceEventNotifier: DeviceEventNotifier?
    /// Saves the Timeline's events still waiting for the write debounce (#517).
    private let flushEvents: @MainActor () -> Void
    /// Makes the gateway detector for each refresh or sync task.
    private let makeGatewayService: @MainActor () -> any GatewayServiceProtocol

    init(
        registerTask: @escaping TaskRegistration = { identifier, queue, launchHandler in
            BGTaskScheduler.shared.register(
                forTaskWithIdentifier: identifier,
                using: queue,
                launchHandler: launchHandler
            )
        },
        submitTask: @escaping TaskSubmission = { try BGTaskScheduler.shared.submit($0) },
        cancelTask: @escaping TaskCancellation = { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: $0) },
        notifications: NotificationService = .shared,
        insightService: any InsightServiceProtocol = PhoneInsight.shared,
        isScanning: @escaping @MainActor () -> Bool = { DeviceDiscoveryService.shared.isScanning },
        probe: MonitoringTargetProbe = BackgroundTaskService.liveProbe,
        flushEvents: @escaping @MainActor () -> Void = { NetworkEventService.shared.flush() },
        makeGatewayService: @escaping @MainActor () -> any GatewayServiceProtocol = { GatewayService() }
    ) {
        self.probe = probe
        self.flushEvents = flushEvents
        self.makeGatewayService = makeGatewayService
        self.registerTask = registerTask
        self.submitTask = submitTask
        self.cancelTask = cancelTask
        self.notifications = notifications
        notificationWriter = NotificationTextWriter(service: insightService, isScanning: isScanning)
    }

    /// Submits a request only once `registerTasks()` has run in this process.
    ///
    /// `BGTaskScheduler.submit` for an identifier that has no registered launch handler does not
    /// return an error — it raises an Objective-C exception
    /// (`-[BGTaskScheduler _handleSubmissionWithoutRegistrationForTaskRequest:error:]`), which Swift
    /// `try`/`catch` cannot intercept, so the process aborts. The `do`/`catch` around every submit
    /// site only ever covered the *error* path. Refusing to submit before registration closes the
    /// exception path entirely; the log line is the signal that launch ordering is wrong (#309).
    private func submitScheduledRequest(_ request: BGTaskRequest) throws {
        guard hasRegisteredTasks else {
            Self.logger.error("Refusing to submit \(request.identifier, privacy: .public) before registerTasks(): it would raise an uncatchable exception")
            return
        }
        try submitTask(request)
    }

    // MARK: - Registration

    func registerTasks() {
        guard !hasRegisteredTasks else {
            Self.logger.debug("Background tasks already registered; skipping duplicate request")
            return
        }
        hasRegisteredTasks = true

        Self.logger.info("Registering background tasks...")

        _ = registerTask(Self.refreshTaskIdentifier, .main) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await self.handleRefreshTask(refreshTask)
            }
        }
        Self.logger.debug("✅ Registered: \(Self.refreshTaskIdentifier)")

        _ = registerTask(Self.syncTaskIdentifier, .main) { task in
            guard let syncTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await self.handleSyncTask(syncTask)
            }
        }
        Self.logger.debug("✅ Registered: \(Self.syncTaskIdentifier)")

        _ = registerTask(Self.scheduledNetworkScanTaskIdentifier, .main) { task in
            guard let scanTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await self.handleScheduledNetworkScanTask(scanTask)
            }
        }
        Self.logger.debug("✅ Registered: \(Self.scheduledNetworkScanTaskIdentifier)")

        Self.logger.info("Background task registration complete")
    }

    // MARK: - Scheduling

    /// Settings › Monitoring › Background Refresh, on by default, covers the refresh and sync tasks.
    /// While it is off, cancels `identifier`'s pending request and returns true (#1101).
    private func isSwitchedOff(cancelling identifier: String) -> Bool {
        guard !UserDefaults.standard.bool(forAppKey: AppSettings.Keys.backgroundRefreshEnabled, default: true) else { return false }
        Self.logger.info("Background refresh disabled, cancelling \(identifier, privacy: .public)")
        cancelTask(identifier)
        return true
    }

    func scheduleRefreshTask() {
        guard !isSwitchedOff(cancelling: Self.refreshTaskIdentifier) else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskIdentifier)

        // Respect user's refresh interval setting, but enforce BGTaskScheduler minimum of 15 minutes
        let userInterval = UserDefaults.standard.integer(forKey: AppSettings.Keys.autoRefreshInterval)
        let interval = userInterval > 0 ? TimeInterval(userInterval) : 60
        let effectiveInterval = max(15 * 60, interval)

        request.earliestBeginDate = Date(timeIntervalSinceNow: effectiveInterval)
        do {
            try submitScheduledRequest(request)
            Self.logger.info("Scheduled refresh task for \(effectiveInterval / 60, format: .fixed(precision: 1)) minutes from now")
        } catch {
            Self.logger.error("Failed to schedule refresh task: \(error)")
        }
    }

    func scheduleSyncTask() {
        guard !isSwitchedOff(cancelling: Self.syncTaskIdentifier) else { return }
        let request = BGProcessingTaskRequest(identifier: Self.syncTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60) // 1 hour
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        do {
            try submitScheduledRequest(request)
            Self.logger.info("Scheduled sync task for 1 hour from now")
        } catch {
            Self.logger.error("Failed to schedule sync task: \(error)")
        }
    }

    // MARK: - Task Handlers

    /// Ends a background task. The events it logged are saved first: iOS can suspend the app as
    /// soon as the task completes, before the write debounce fires, and an app terminated while
    /// suspended loses them (#517).
    func finish(success: Bool, completing setTaskCompleted: (Bool) -> Void) {
        flushEvents()
        setTaskCompleted(success)
    }

    func handleRefreshTask(_ task: some BackgroundTaskHandle) async {
        let taskStartTime = Date()
        Self.logger.info("📱 Refresh task started")

        // Schedule the next refresh
        scheduleRefreshTask()

        // Set by the expiration handler before it returns, so a check that runs before the main
        // actor reaches the handler's completion still sees the expiry.
        let expired = OSAllocatedUnfairLock(initialState: false)
        var taskCancelled: Bool { expired.withLock { $0 } }
        let completionGuard = OSAllocatedUnfairLock(initialState: false)
        func complete(_ success: Bool) {
            let shouldComplete = completionGuard.withLock { didComplete -> Bool in
                guard !didComplete else { return false }
                didComplete = true
                return true
            }
            if shouldComplete {
                let duration = Date().timeIntervalSince(taskStartTime)
                Self.logger.info("📱 Refresh task completed: success=\(success), duration=\(duration, format: .fixed(precision: 2))s, cancelled=\(taskCancelled)")
                finish(success: success) { task.setTaskCompleted(success: $0) }
            }
        }

        // Ensure we complete the task exactly once
        defer {
            complete(!taskCancelled)
        }

        // Turned off since it was scheduled: ends here, before any network activity (#1101).
        guard !isSwitchedOff(cancelling: Self.refreshTaskIdentifier) else { return }

        // Check network status and update widget data
        task.expirationHandler = {
            Self.logger.warning("⏰ Refresh task expiration handler called")
            expired.withLock { $0 = true }
            Task { @MainActor in
                complete(false)
            }
        }

        let networkMonitor = NetworkMonitorService.shared
        let gatewayService = makeGatewayService()

        guard !taskCancelled else {
            Self.logger.info("Task expired before gateway detection")
            return
        }
        Self.logger.debug("Detecting gateway...")
        await gatewayService.detectGateway()
        guard !taskCancelled else {
            Self.logger.info("Task cancelled after gateway detection")
            return
        }

        // Update shared UserDefaults for widget
        let defaults = UserDefaults(suiteName: AppSettings.appGroupSuiteName) ?? .standard
        defaults.set(networkMonitor.isConnected, forKey: AppSettings.Keys.widgetIsConnected)
        defaults.set(networkMonitor.connectionType.displayName, forKey: AppSettings.Keys.widgetConnectionType)

        if let gateway = saveRouterTime(gatewayService.gateway, to: defaults) {
            Self.logger.debug("Gateway detected: \(gateway.ipAddress)")

            // Trigger high latency notification if above threshold
            if let latency = gateway.latency, let threshold = notifications.highLatencyAlertThreshold, latency > Double(threshold) {
                let host = gateway.ipAddress
                await post([(.highLatency(name: nil, host: host, latencyMs: latency, thresholdMs: threshold), { [notifications] body in
                    notifications.notifyHighLatency(host: host, latency: latency, generatedBody: body)
                })], wordBodies: !taskCancelled)
            }
        } else {
            Self.logger.debug("No gateway detected")
        }

        // Check monitoring targets
        guard !taskCancelled else {
            Self.logger.info("Task cancelled before monitoring targets")
            return
        }
        Self.logger.debug("Checking monitoring targets...")
        await checkMonitoringTargets()

        guard !taskCancelled else {
            Self.logger.info("Task cancelled before widget reload")
            return
        }
        // Reload widget timeline
        Self.logger.debug("Reloading widget timelines")
        WidgetCenter.shared.reloadAllTimelines()

        // Last, so a slow probe never delays the widget (#491).
        await recordHealthSample(isCancelled: { taskCancelled })
    }

    func handleSyncTask(_ task: some BackgroundTaskHandle) async {
        let taskStartTime = Date()
        Self.logger.info("🔄 Sync task started")

        // Schedule the next sync
        scheduleSyncTask()

        // Set by the expiration handler before it returns, so a check that runs before the main
        // actor reaches the handler's completion still sees the expiry.
        let expired = OSAllocatedUnfairLock(initialState: false)
        var taskCancelled: Bool { expired.withLock { $0 } }
        let completionGuard = OSAllocatedUnfairLock(initialState: false)
        func complete(_ success: Bool) {
            let shouldComplete = completionGuard.withLock { didComplete -> Bool in
                guard !didComplete else { return false }
                didComplete = true
                return true
            }
            if shouldComplete {
                let duration = Date().timeIntervalSince(taskStartTime)
                Self.logger.info("🔄 Sync task completed: success=\(success), duration=\(duration, format: .fixed(precision: 2))s, cancelled=\(taskCancelled)")
                finish(success: success) { task.setTaskCompleted(success: $0) }
            }
        }

        // Ensure we complete the task exactly once
        defer {
            complete(!taskCancelled)
        }

        // Turned off since it was scheduled: ends here, before any network activity (#1101).
        guard !isSwitchedOff(cancelling: Self.syncTaskIdentifier) else { return }

        task.expirationHandler = {
            Self.logger.warning("⏰ Sync task expiration handler called")
            expired.withLock { $0 = true }
            Task { @MainActor in
                complete(false)
            }
        }

        let networkMonitor = NetworkMonitorService.shared
        let gatewayService = makeGatewayService()
        let publicIPService = PublicIPService()

        // Full network check
        guard !taskCancelled else {
            Self.logger.info("Task expired before gateway detection")
            return
        }
        Self.logger.debug("Detecting gateway...")
        await gatewayService.detectGateway()

        guard !taskCancelled else {
            Self.logger.info("Task cancelled after gateway detection")
            return
        }
        Self.logger.debug("Fetching public IP...")
        await publicIPService.fetchPublicIP(forceRefresh: true)

        // Update shared UserDefaults for widget
        let defaults = UserDefaults(suiteName: AppSettings.appGroupSuiteName) ?? .standard
        defaults.set(networkMonitor.isConnected, forKey: AppSettings.Keys.widgetIsConnected)
        defaults.set(networkMonitor.connectionType.displayName, forKey: AppSettings.Keys.widgetConnectionType)

        if let gateway = saveRouterTime(gatewayService.gateway, to: defaults) {
            Self.logger.debug("Gateway: \(gateway.ipAddress)")
        }

        if let isp = publicIPService.ispInfo {
            defaults.set(isp.publicIP, forKey: AppSettings.Keys.widgetPublicIP)
            Self.logger.debug("Public IP: \(isp.publicIP)")
        }

        // Check monitoring targets
        guard !taskCancelled else {
            Self.logger.info("Task cancelled before monitoring targets")
            return
        }
        Self.logger.debug("Checking monitoring targets...")
        await checkMonitoringTargets()

        guard !taskCancelled else {
            Self.logger.info("Task cancelled before widget reload")
            return
        }
        // Reload widget timeline
        Self.logger.debug("Reloading widget timelines")
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Saves the router's reply time for the widget and returns the router. A guessed address isn't one (#1148),
    /// and with no router the last network's time goes too.
    func saveRouterTime(_ gateway: GatewayInfo?, to defaults: UserDefaults) -> GatewayInfo? {
        let router = gateway?.isAssumed == false ? gateway : nil
        defaults.set(router?.latencyText, forKey: AppSettings.Keys.widgetGatewayLatency)
        return router
    }

    func scheduleNetworkScanTask() {
        guard (UserDefaults.standard.object(forKey: "scheduledScan_enabled") as? Bool) == true else {
            Self.logger.info("Scheduled network scan disabled, cancelling task")
            cancelTask(Self.scheduledNetworkScanTaskIdentifier)
            return
        }
        let intervalRaw = UserDefaults.standard.integer(forKey: "scheduledScan_interval")
        let interval = TimeInterval(intervalRaw > 0 ? intervalRaw : 3600)
        let request = BGProcessingTaskRequest(identifier: Self.scheduledNetworkScanTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: max(15 * 60, interval))
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        do {
            try submitScheduledRequest(request)
            Self.logger.info("Scheduled network scan task for \(max(15 * 60, interval) / 60, format: .fixed(precision: 1)) minutes from now")
        } catch {
            Self.logger.error("Failed to schedule network scan task: \(error)")
        }
    }

    func handleScheduledNetworkScanTask(_ task: some BackgroundTaskHandle) async {
        let taskStartTime = Date()
        Self.logger.info("🔍 Network scan task started")

        scheduleNetworkScanTask()

        guard (UserDefaults.standard.object(forKey: "scheduledScan_enabled") as? Bool) == true else {
            Self.logger.info("Network scan task disabled in settings")
            finish(success: true) { task.setTaskCompleted(success: $0) }
            return
        }

        var taskCancelled = false
        let completionGuard = OSAllocatedUnfairLock(initialState: false)
        func complete(_ success: Bool) {
            let shouldComplete = completionGuard.withLock { didComplete -> Bool in
                guard !didComplete else { return false }
                didComplete = true
                return true
            }
            if shouldComplete {
                let duration = Date().timeIntervalSince(taskStartTime)
                Self.logger.info("🔍 Network scan task completed: success=\(success), duration=\(duration, format: .fixed(precision: 2))s, cancelled=\(taskCancelled)")
                finish(success: success) { task.setTaskCompleted(success: $0) }
            }
        }
        defer { complete(!taskCancelled) }

        task.expirationHandler = {
            Self.logger.warning("⏰ Network scan task expiration handler called")
            Task { @MainActor in
                taskCancelled = true
                DeviceDiscoveryService.shared.stopScan()
                complete(false)
            }
        }

        Self.logger.debug("Starting network scan...")
        let scanBefore = DeviceDiscoveryService.shared.lastScanDate
        // The network this phone is on now, detected again: the saved local profile can still
        // describe the network it left (a move from home to the office), and the scan's devices
        // carry this network so they are saved as its devices.
        let network = CurrentNetwork.detected()
        await DeviceDiscoveryService.shared.scanNetwork(profile: network)
        guard !taskCancelled else {
            Self.logger.info("Task cancelled after network scan")
            return
        }

        let devices = DeviceDiscoveryService.shared.discoveredDevices
        Self.logger.info("Network scan found \(devices.count) device(s)")
        // Only a scan that finished during this task; `lastScanDate` moves when one does, with
        // `completedScanDevices` as its list. Its alerts come from the device events of the
        // reconcile that applied it, this one's or the foreground updater's, posted by the
        // device-event notifier (#603, #619); the task waits for them before it ends.
        // Only while no path update or resume happened since it started (#628), checked in the same
        // main-actor block as the reconcile.
        if let scanDate = DeviceDiscoveryService.shared.lastScanDate, scanDate != scanBefore,
           let token = DeviceDiscoveryService.shared.completedScanToken, !NetworkJoinClock.shared.isCurrent(token) {
            // Stale before it was saved: retracted as dropped, so it leaves no trace (#628).
            DeviceDiscoveryService.shared.retractScan(token)
        } else if let scanDate = DeviceDiscoveryService.shared.lastScanDate, scanDate != scanBefore,
           reconcileSavedDevices(
               DeviceDiscoveryService.shared.completedScanDevices, macSightings: DeviceDiscoveryService.shared.completedScanMacSightings,
               scanDate: scanDate, network: network?.id
           ) {
            ScanRecovery.shared.scanSaved()
        }
        await deviceEventAlertsPosted()
    }

}

// MARK: - Saved devices (#582)

extension BackgroundTaskService {
    /// Puts a background scan into the saved device rows, as the foreground updater does, through
    /// the app's own container, so the next look at a device shows this scan. A device that carries
    /// no network is `network`'s, the live network when the scan started; with none, nothing is
    /// saved. The foreground updater skips the same scan.
    @discardableResult
    func reconcileSavedDevices(_ devices: [DiscoveredDevice], macSightings: [DiscoveredDevice] = [], scanDate: Date, network: UUID?) -> Bool {
        guard let container = AppModelStore.sharedContainer() else {
            Self.logger.error("Failed to open the store to save scanned devices")
            return false
        }
        return Self.reconcileAndPublish(
            devices, macSightings: macSightings, scanDate: scanDate, network: network, in: container, dispatcher: DeviceEventDispatcher.shared
        )
    }

    /// Reconciles a background scan, then, once it saved, publishes each scanned network's
    /// saved-device summary and so the widget (#594), as the foreground updater's `onSaved` does.
    /// Its device events go to `dispatcher`: the Timeline, the scheduler's diff and the scan's
    /// alerts (#603). Returns whether the scan saved.
    @discardableResult
    static func reconcileAndPublish(
        _ devices: [DiscoveredDevice],
        macSightings: [DiscoveredDevice] = [],
        scanDate: Date,
        network: UUID?,
        in container: ModelContainer,
        history: ScanHistory = ScanHistory(),
        summaries: SavedDeviceSummaryModel = .shared,
        defaults: UserDefaults = UserDefaults(suiteName: AppSettings.appGroupSuiteName) ?? .standard,
        reloadWidget: Bool = true,
        dispatcher: any DeviceEventDispatcherProtocol,
        now: Date = Date()
    ) -> Bool {
        // Its own context on the app's container: a failed save rolls back only this scan, never
        // device detail's unsaved edits in the main context.
        let context = ModelContext(container)
        let reconciler = ScanReconciler(context: context, history: history, dispatcher: dispatcher)
        guard DeviceRecordUpdater.reconcile(
            devices, macSightings: macSightings, scanDate: scanDate, network: network, with: reconciler, now: now
        ) else {
            return false
        }
        summaries.publish(
            savedScan: devices, networks: Set(devices.compactMap { $0.networkProfileID ?? network }), in: context,
            presence: history.presenceSnapshot(now: now), defaults: defaults, reloadWidget: reloadWidget
        )
        return true
    }
}

/// Posts the scan alerts of every applied reconcile's device events (#619), foreground or
/// background: the dispatcher delivers each reconcile's events once, so each change alerts once.
/// Batches post in order, one after another; `posted()` waits for every one delivered so far.
@MainActor
final class DeviceEventNotifier {
    typealias Post = @MainActor (ScanDiff) async -> Void

    private let dispatcher: any DeviceEventDispatcherProtocol
    private let post: Post
    private var subscription: UUID?
    /// The last queued post; each waits for the one before it.
    private var queue: Task<Void, Never>?

    init(dispatcher: any DeviceEventDispatcherProtocol, post: @escaping Post) {
        self.dispatcher = dispatcher
        self.post = post
        subscription = dispatcher.subscribe(owner: self) { [weak self] batch in
            self?.enqueue(ScanDiff(batch))
        }
    }

    private func enqueue(_ diff: ScanDiff) {
        guard !diff.newDevices.isEmpty || !diff.removedDevices.isEmpty else { return }
        let previous = queue
        queue = Task { [post] in
            await previous?.value
            await post(diff)
        }
    }

    /// Returns once every alert queued so far, and any queued while waiting, is posted.
    func posted() async {
        while let current = queue {
            await current.value
            if queue == current {
                return
            }
        }
    }
}

// MARK: - Alerts (#453)

extension BackgroundTaskService {
    /// One alert waiting for its body: the event the model words, and how to post it.
    typealias PendingAlert = (event: NotificationEvent, post: @MainActor (_ generatedBody: String?) -> Void)

    /// Posts `alerts`, awaited so a background task doesn't end before they are sent. Bodies are
    /// worded first (at most `NotificationTextWriter.timeout`) unless `wordBodies` is false,
    /// as when the task is being cancelled.
    func post(_ alerts: [PendingAlert], wordBodies: Bool = true) async {
        guard !alerts.isEmpty else { return }
        let bodies = wordBodies
            ? await notificationWriter.bodies(for: alerts.map(\.event))
            : Array(repeating: nil, count: alerts.count)
        for (alert, body) in zip(alerts, bodies) {
            alert.post(body)
        }
    }

    /// Notifies the scan alerts of every reconcile `dispatcher` delivers from now on (#619), once;
    /// the app calls it at launch with the shared dispatcher.
    func notifyDeviceEvents(from dispatcher: any DeviceEventDispatcherProtocol) {
        guard deviceEventNotifier == nil else { return }
        deviceEventNotifier = DeviceEventNotifier(dispatcher: dispatcher) { [weak self] diff in
            await self?.notifyScanChanges(diff)
        }
    }

    /// Waits until the device-event alerts delivered so far are posted.
    func deviceEventAlertsPosted() async {
        await deviceEventNotifier?.posted()
    }

    /// Alerts for an applied scan's new and missing devices, foreground or background (from the
    /// device-event notifier), only while scheduled scanning is on, with the user's toggles applied. The UI-test notification demo calls this too. A diff from device events names each device
    /// by its device (#594, #603) and has one entry per device, however many interfaces it has.
    func notifyScanChanges(_ diff: ScanDiff, wordBodies: Bool = true) async {
        // Scan alerts belong to scheduled scanning, as before #619: a user who never turned it on
        // gets none from the scans they run themselves.
        guard (UserDefaults.standard.object(forKey: "scheduledScan_enabled") as? Bool) == true else { return }
        let notifyNew     = (UserDefaults.standard.object(forKey: "scheduledScan_notifyNew") as? Bool) ?? true
        let notifyMissing = (UserDefaults.standard.object(forKey: "scheduledScan_notifyMissing") as? Bool) ?? true

        var alerts: [PendingAlert] = []
        if notifyNew, notifications.isNewDeviceAlertEnabled {
            alerts += diff.newDevices.map { device in
                let event = NotificationEvent.newDevice(
                    NotificationDevice(name: device.displayName, ipAddress: device.ipAddress, maker: device.maker)
                )
                return (event, { [notifications] body in
                    notifications.notifyNewDevice(ipAddress: device.ipAddress, hostname: device.hostname, generatedBody: body)
                })
            }
        }
        if notifyMissing, notifications.isTargetDownAlertEnabled {
            alerts += diff.removedDevices.map { device in
                let name = device.displayName
                return (.targetDown(name: name, host: device.ipAddress), { [notifications] body in
                    notifications.notifyTargetDown(name: name, host: device.ipAddress, generatedBody: body)
                })
            }
        }
        await post(alerts, wordBodies: wordBodies)
    }
}

// MARK: - Monitoring Target Checks

extension BackgroundTaskService {
    private func checkMonitoringTargets() async {
        let checkStartTime = Date()

        // The app's own container (or the one kept fallback), never a second one over the same file.
        guard let modelContainer = AppModelStore.sharedContainer() else {
            Self.logger.error("Failed to create ModelContainer for background task")
            return
        }

        let context = ModelContext(modelContainer)
        let descriptor = FetchDescriptor<MonitoringTarget>(
            predicate: #Predicate { $0.isEnabled }
        )

        guard let targets = try? context.fetch(descriptor) else {
            Self.logger.error("Failed to fetch monitoring targets")
            return
        }

        Self.logger.info("Checking \(targets.count) monitoring target(s)")

        // Each alert is posted as soon as its target is checked, so a slow probe later in the
        // list can't hold back an outage already found. Past the burst limit, fixed text.
        var postedAlerts = 0
        func postNow(_ alert: PendingAlert) async {
            await post([alert], wordBodies: postedAlerts < NotificationTextWriter.burstLimit)
            postedAlerts += 1
        }
        for target in targets {
            let wasOnline = target.isOnline
            let checkResult = await checkTarget(target)

            if checkResult.success, let latency = checkResult.latency {
                target.recordSuccess(latency: latency)

                // Check for high latency
                if let threshold = notifications.highLatencyAlertThreshold, latency > Double(threshold) {
                    let (name, host) = (target.name, target.host)
                    await postNow((.highLatency(name: name, host: host, latencyMs: latency, thresholdMs: threshold), { [notifications] body in
                        notifications.notifyHighLatency(host: host, latency: latency, generatedBody: body)
                    }))
                }
            } else {
                target.recordFailure()

                // Notify if target just went down
                if wasOnline && !target.isOnline {
                    Self.logger.warning("Target went down: \(target.name) (\(target.host))")
                    if notifications.isTargetDownAlertEnabled {
                        let (name, host) = (target.name, target.host)
                        await postNow((.targetDown(name: name, host: host), { [notifications] body in
                            notifications.notifyTargetDown(name: name, host: host, generatedBody: body)
                        }))
                    }
                }
            }
        }

        // Save context
        do {
            try context.save()
            let duration = Date().timeIntervalSince(checkStartTime)
            Self.logger.info("Monitoring targets checked in \(duration, format: .fixed(precision: 2))s")
        } catch {
            Self.logger.error("Failed to save monitoring target updates: \(error.localizedDescription)")
        }
    }

    private func checkTarget(_ target: MonitoringTarget) async -> (success: Bool, latency: Double?) {
        let startTime = Date()

        switch target.targetProtocol {
        case .tcp, .icmp:
            // ICMP needs raw sockets, which background tasks can't use: both connect over TCP.
            return await probe.check(target)

        case .http, .https:
            let result = await httpCheck(target: target)
            let latency = result ? Date().timeIntervalSince(startTime) * 1000 : nil
            return (result, latency)
        }
    }

    /// The real probe: a TCP connection with `NWConnection`.
    nonisolated static var liveProbe: MonitoringTargetProbe {
        MonitoringTargetProbe { host, port, timeout in await tcpConnect(host: host, port: port, timeout: timeout) }
    }

    nonisolated private static func tcpConnect(host: String, port: Int, timeout: TimeInterval) async -> Bool {
        // A target's address is an IP or a hostname; each has its own redaction.
        let address = IPv4Address(host) == nil ? LogSanitizer.redactHostname(host) : LogSanitizer.redactIP(host)
        logger.debug("TCP check: \(address):\(port) (timeout: \(timeout)s)")
        return await withTaskGroup(of: Bool?.self) { group in
            let connection = NWConnection(
                host: NWEndpoint.Host(host),
                port: NWEndpoint.Port(integerLiteral: UInt16(port)),
                using: .tcp
            )

            // Timeout task
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                connection.cancel()
                return nil
            }

            // Connection task
            group.addTask {
                let resumeState = NetMonitorCore.ResumeState()
                return await withCheckedContinuation { continuation in
                    connection.stateUpdateHandler = { state in
                        Task {
                            switch state {
                            case .ready:
                                if await resumeState.tryResume() {
                                    continuation.resume(returning: true)
                                }
                            case .failed, .cancelled:
                                if await resumeState.tryResume() {
                                    continuation.resume(returning: false)
                                }
                            default:
                                break
                            }
                        }
                    }
                    connection.start(queue: .global())
                }
            }

            // Wait for first result; group.next() returns (Bool?)? because element type is Bool?
            let nextResult: Bool? = await (group.next()).flatMap { $0 }
            let result = nextResult ?? false
            group.cancelAll()
            connection.cancel()
            Self.logger.debug("TCP check result: \(result)")
            return result
        }
    }

    private func httpCheck(target: MonitoringTarget) async -> Bool {
        let scheme = target.targetProtocol == .https ? "https" : "http"
        let port = target.port ?? (target.targetProtocol == .https ? 443 : 80)
        let urlString = "\(scheme)://\(target.host):\(port)"

        guard let url = URL(string: urlString) else { return false }

        var request = URLRequest(url: url, timeoutInterval: target.timeout)
        request.httpMethod = "HEAD"

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let httpResponse = response as? HTTPURLResponse {
                return (200...399).contains(httpResponse.statusCode)
            }
            return false
        } catch {
            return false
        }
    }
}
