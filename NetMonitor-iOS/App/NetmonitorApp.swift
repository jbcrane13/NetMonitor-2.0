import SwiftUI
import NetMonitorCore
import SwiftData
import BackgroundTasks
import UIKit

@main
struct NetmonitorApp: App {
    // periphery:ignore
    @AppStorage("selectedTheme") private var selectedTheme: String = "system"
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @State private var showOnboarding = false
    @State private var deepLinkRouter = DeepLinkRouter()
    @State private var environment: AppEnvironment
    @State private var speedTestScheduler: ScheduledSpeedTestRunner?
    @State private var networkChangeMonitor: LocalNetworkChangeMonitor?
    /// Logs connectivity and device changes for the Timeline.
    @State private var eventListener: EventListenerService?
    /// Puts every finished scan into the saved device rows (#582).
    @State private var deviceRecordUpdater: DeviceRecordUpdater?
    /// What saved devices' statuses mean now (#583), shared by every device view.
    @State private var presence = DevicePresenceModel()
    /// The connected Mac's inventory, computed once per change for every device view (#585).
    @State private var macInventory: MacInventoryModel?
    /// Counts a return from the background as a join and starts its scan (#709, #718).
    @State private var foregroundReturn = ForegroundReturn(joinClock: .shared)
    @Environment(\.scenePhase) private var scenePhase

    private static var isUITesting: Bool {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--uitesting") || args.contains("--uitesting-reset") {
            return true
        }

        let env = ProcessInfo.processInfo.environment
        if env["UITEST_MODE"] == "1" ||
            env["XCUITest"] == "1" ||
            env["XCTestConfigurationFilePath"] != nil {
            return true
        }

        return false
    }

    private static let persistenceOutcome: PersistenceBootstrapOutcome<ModelContainer> = {
        let schema = AppModelStore.schema
        let modelConfiguration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: Self.isUITesting,
            allowsSave: true,
            cloudKitDatabase: .none
        )

        do {
            return try PersistenceBootstrap.load(
                persistentStore: {
                    try ModelContainer(for: schema, configurations: [modelConfiguration])
                },
                fallbackStore: {
                    let fallback = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
                    return try ModelContainer(for: schema, configurations: [fallback])
                }
            )
        } catch {
            fatalError("Could not create recovery ModelContainer: \(error)")
        }
    }()

    private var sharedModelContainer: ModelContainer { Self.persistenceOutcome.store }

    init() {
        // Before any scene, background task or intent can commit device rows (#628).
        Self.configureJoinClock(.shared) { id in
            NetworkProfileManager.observationNetworkIsCurrent(id)
                // The UI-test discovery stamps its fixed network, the current one under the fixture.
                || (UITestFakeDeviceFeed.isEnabled && id == UITestBootstrap.networkProfileID)
        }
        // Before `.live()` first loads `NetworkEventService.shared`, so a UI test's legacy
        // events are in place to migrate (#491).
        UITestBootstrap.prepareEventHistoryIfNeeded()
        // The retired change registry and scan-diff baseline (#603) are dead data now (#619).
        LegacyDeviceChangeRegistry.clearOnce()
        let environment = AppEnvironment.live()
        // Every scan the app starts by itself asks first: none without a store or before onboarding
        // has asked for local network access, and under a UI test only the ones the test asked for.
        environment.discoveryRefresh.allowsAutomaticScan = { trigger in
            DiscoveryRefresh.automaticScanAllowed(
                uiTesting: Self.isUITesting,
                uiTestOptIn: trigger == .launch ? UITestBootstrap.scansAtLaunch : UITestBootstrap.scansOnForegroundReturn,
                storeDegraded: Self.persistenceOutcome.isDegraded,
                onboarded: UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
            )
        }
        _environment = State(initialValue: environment)
        // The Timeline listens for device events from launch (#603), so a scan a background launch
        // reconciles before any view appears is logged; `onAppear` starts the rest of its watching.
        if Self.isUITesting ? UITestBootstrap.recordsEvents : !Self.persistenceOutcome.isDegraded {
            _eventListener = State(initialValue: EventListenerService(
                eventService: environment.eventService,
                discoveryService: environment.deviceDiscovery,
                currentNetworkProfileID: environment.currentNetworkProfileID,
                dispatcher: DeviceEventDispatcher.shared
            ))
        }
        // Background work writes through this container's main context (#582).
        AppModelStore.container = Self.persistenceOutcome.store
        // Device groups made consistent, and serial notes lines moved into the field (#561, #594).
        DeviceStoreMaintenance.runAtLaunch(on: Self.persistenceOutcome.store)
        guard !Self.isUITesting else {
            // Before any view loads, so the dashboard's first brief sees the seeded events.
            UITestBootstrap.seedEventsIfNeeded()
            UITestBootstrap.seedRangeEventsIfNeeded()
            UITestBootstrap.logTestEventIfRequested()
            return
        }
        // New and missing device alerts from every applied scan, foreground or background, before
        // any reconcile can run (#619).
        BackgroundTaskService.shared.notifyDeviceEvents(from: DeviceEventDispatcher.shared)
        BackgroundTaskService.shared.registerTasks()
    }

    /// Starts the Timeline's connectivity and scan watching once, on the listener made at launch
    /// (the environment's discovery service and network); device entries come from the
    /// reconciled scans' device events, logged since launch (#603).
    private func startEventListener() {
        guard let eventListener, !eventListener.isRunning else { return }
        eventListener.start()
    }

    /// Starts computing the connected Mac's inventory for the device views, once (#585).
    private func startMacInventory() {
        guard macInventory == nil else { return }
        let model = MacInventoryModel(
            connection: environment.macConnection, discovery: environment.deviceDiscovery, presence: presence,
            context: sharedModelContainer.mainContext
        )
        model.start()
        macInventory = model
    }

    /// A token's network must still be where the phone is (#628). Called from `init`, so a
    /// background task or intent launched without the scene never runs with the closed default.
    static func configureJoinClock(_ clock: NetworkJoinClock, networkIsCurrent: @escaping @MainActor (UUID) -> Bool) {
        clock.networkIsCurrent = networkIsCurrent
    }

    /// #628: a dropped scan gets one replacement through `ScanRecovery`, of the manual network it
    /// scanned or the network the phone is on now. Not under unit tests.
    private func startScanRecovery() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        let refresh = environment.discoveryRefresh
        ScanRecovery.shared.rescan = { profile in
            Task {
                // One retracted since it finished is reported by the drop it raises, not as completed.
                if let scan = await refresh.replaceDroppedScan(of: profile, admit: { ScanRecovery.shared.admitReplacement(of: profile) }),
                   refresh.isCurrent(scan) {
                    ScanRecovery.shared.replacementCompleted(of: profile, scan: scan)
                }
            }
        }
        // The UI-test devices carry the UI-test network's ID.
        ScanRecovery.shared.phonesNetwork = {
            UITestFakeDeviceFeed.isEnabled ? UITestBootstrap.networkProfileID : CurrentNetwork.detected()?.id
        }
        DeviceDiscoveryService.shared.onScanDropped = { ScanRecovery.shared.scanDropped($0) }
    }

    /// A cold launch scans whatever the last scan's age (#718); called once the launch's services
    /// are up, and again when onboarding is dismissed. Not before onboarding has asked for local
    /// network access: the scan would raise that prompt first.
    private func scanAtLaunch() {
        // Not for a launch in the background (a refresh task, a Shortcut): that work runs its own
        // scan, which the service would ignore during this one. The first time the app is opened
        // then counts as a return, which scans.
        guard scenePhase != .background, environment.discoveryRefresh.allowsAutomaticScan(.launch) else { return }
        // Detects and saves the local network first, so the scan's devices are filed under it. On a
        // network other than the one last saved, the network change scans it itself.
        if networkChangeMonitor?.checkNow() == true {
            return
        }
        Task { await environment.discoveryRefresh.request(.launch) }
    }

    /// Starts keeping the saved device rows current after each scan, once (#582).
    private func startDeviceRecordUpdater() {
        guard deviceRecordUpdater == nil else { return }
        let updater = DeviceRecordUpdater(
            discoveryService: environment.deviceDiscovery,
            // Its own context on the app's container: a failed save rolls back only the scan, never
            // device detail's unsaved edits in the main context, which sees the saved rows (#589).
            // Its applied scans' device events go to the Timeline and the scheduler's diff (#603).
            reconciler: ScanReconciler(context: ModelContext(sharedModelContainer), dispatcher: DeviceEventDispatcher.shared),
            // Read only, and only a live network: a device without one is never filed under a
            // network the phone has left (#589).
            currentNetworkProfileID: { CurrentNetwork.detected()?.id },
            clock: UITestBootstrap.scanClock ?? Date.init,
            onSaved: { [presence, sharedModelContainer] networks, devices, date in
                // Rows were reconciled: those networks' replacements are no longer owed (#628).
                ScanRecovery.shared.scanSaved(networks: networks, date: date)
                presence.refresh()
                // The dashboard count and the widget, from the saved devices this scan updated (#594).
                SavedDeviceSummaryModel.shared.publish(
                    savedScan: devices, networks: networks, in: sharedModelContainer.mainContext, presence: presence.snapshot
                )
            }
        )
        updater.start()
        deviceRecordUpdater = updater
    }

    // Respect user's appearance preference (light/dark/system)
    private var resolvedColorScheme: ColorScheme? {
        switch selectedTheme {
        case "light": return .light
        case "dark": return .dark
        default: return nil  // "system" — follow OS setting
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let recovery = Self.persistenceOutcome.recovery {
                    PersistenceRecoveryView(recovery: recovery)
                } else {
                    ContentView(env: environment)
                }
            }
                .preferredColorScheme(resolvedColorScheme)
                .accessibilityIdentifier("screen_main")
                .environment(environment)
                .environment(presence)
                .environment(macInventory)
                .environment(deepLinkRouter)
                .onOpenURL { url in
                    deepLinkRouter.handle(url: url)
                }
                .sheet(isPresented: $showOnboarding, onDismiss: scanAtLaunch) {
                    OnboardingView(isPresented: $showOnboarding)
                }
                .onAppear {
                    UITestBootstrap.configureIfNeeded()
                    UITestBootstrap.seedReportDataIfNeeded(in: sharedModelContainer.mainContext)
                    UITestBootstrap.seedTimelineDeviceIfNeeded(in: sharedModelContainer.mainContext)
                    UITestBootstrap.seedRuleDevicesIfNeeded(in: sharedModelContainer.mainContext)
                    UITestBootstrap.seedPastDeviceIfNeeded(in: sharedModelContainer.mainContext)
                    UITestBootstrap.seedEarlierScanIfNeeded(in: sharedModelContainer.mainContext)
                    UITestBootstrap.seedDeviceGroupIfNeeded(in: sharedModelContainer.mainContext)
                    UITestBootstrap.seedGroupSuggestionIfNeeded(in: sharedModelContainer.mainContext)
                    // Ask your network (#452)
                    UITestBootstrap.seedAskIfNeeded(in: sharedModelContainer.mainContext)
                    if UITestBootstrap.recordsEvents {
                        startEventListener()
                    }
                    // Saved device rows follow every scan, in UI tests too (#582).
                    startDeviceRecordUpdater()
                    // A dropped scan gets one replacement, in UI tests too (#628).
                    startScanRecovery()
                    // After any UI-test reset of the scan history; then every minute (#583).
                    presence.refresh()
                    presence.startTicking()
                    startMacInventory()

                    if Self.isUITesting || Self.persistenceOutcome.isDegraded {
                        // Only a UI test that asked for the launch scan gets one (UITEST_LAUNCH_SCAN).
                        scanAtLaunch()
                        return
                    }

                    // Initialize Sentry error tracking
                    ObservabilityService.shared.configure(
                        dsn: nil,
                        environment: "production"
                    )

                    showOnboarding = !hasCompletedOnboarding

                    // Start network monitor early so the first dashboard render
                    // sees real connectivity instead of the default "No Connection".
                    _ = NetworkMonitorService.shared
                    // When the phone joined its network: Ask pings only after a scan since (#579).
                    _ = NetworkJoinClock.shared

                    // Start event listener to log connectivity/device changes for Timeline.
                    startEventListener()

                    BackgroundTaskService.shared.scheduleRefreshTask()
                    BackgroundTaskService.shared.scheduleSyncTask()
                    // The scheduled scan reschedules itself, but someone has to ask for the first
                    // one (#582: background scans keep the saved devices current).
                    BackgroundTaskService.shared.scheduleNetworkScanTask()

                    // Request notification authorization
                    Task {
                        _ = await NotificationService.shared.requestAuthorization()
                    }

                    // Prune data older than the configured retention period
                    DataMaintenanceService.pruneExpiredData(modelContext: sharedModelContainer.mainContext)

                    // Optional scheduled speed tests while the app is open, off by default (#398).
                    if speedTestScheduler == nil {
                        let runner = IOSScheduledSpeedTest.makeScheduler(modelContext: sharedModelContainer.mainContext)
                        runner.start()
                        speedTestScheduler = runner
                    }

                    // On joining a different network, drop the old network's devices and
                    // scan the new one, the way the Mac does (#359).
                    if networkChangeMonitor == nil {
                        let monitor = LocalNetworkChangeMonitor(profileManager: NetworkProfileManager()) { local in
                            Task { await environment.discoveryRefresh.networkChanged(to: local) }
                        }
                        monitor.start()
                        networkChangeMonitor = monitor
                    }

                    scanAtLaunch()
                }
                .onChange(of: scenePhase) { previous, phase in
                    // Back from the background: the return counts as a join (#579, #709), the network
                    // is detected again, and the devices are scanned again (#718), if automatic scans
                    // are allowed (`allowsAutomaticScan`).
                    foregroundReturn.sceneChanged(
                        from: previous,
                        to: phase,
                        networkChanged: { networkChangeMonitor?.checkNow() ?? false },
                        refresh: { Task { await environment.discoveryRefresh.request(.foregroundReturn) } }
                    )
                    // A manual network's replacement that could not start in the background (#718).
                    if phase == .active {
                        ScanRecovery.shared.returnedToForeground()
                    }
                    // Save events still waiting for the write debounce before iOS suspends the app (#491).
                    if phase == .background {
                        NetworkEventService.shared.flush()
                    }
                }
        }
        .modelContainer(sharedModelContainer)
    }
}
