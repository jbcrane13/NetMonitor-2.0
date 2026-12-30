import Foundation
import NetMonitorCore

/// The one place the Mac's alert wiring lives (#486).
///
/// Owns the notifier (master switch, target down, recovery, latency crossing, new device) and
/// the rule alerts, and `attach` points the session's and coordinator's callbacks at them.
/// The handlers are internal so tests can drive them without a real session.
@MainActor
final class MacAlertDispatcher {
    private let defaults: UserDefaults
    private let notifier: MacAlertNotifier
    private var rules: MacRuleAlerts?
    private let store: AlertRuleStore
    private let currentRouter: @MainActor () -> String?
    /// The coordinator whose devices and network ID each alert carries.
    private weak var discovery: DeviceDiscoveryCoordinator?
    /// Targets whose last check failed, with where the Mac was when it started. A target that follows its device to
    /// a new address starts there without a last result: this makes an answer there the end of the outage (#1059).
    private var failing: [UUID: JoinToken] = [:]

    /// With `insightService`, alert bodies are worded by the on-device model (#453); rule
    /// alerts keep the user's own text. `currentDevices` stands in for the attached
    /// coordinator's devices and network, for tests.
    init(
        service: NotificationService,
        store: AlertRuleStore,
        defaults: UserDefaults = .standard,
        insightService: (any InsightServiceProtocol)? = nil,
        currentDevices: (@MainActor () -> (devices: [LocalDevice], networkID: UUID?))? = nil,
        currentRouter: @escaping @MainActor () -> String? = { DefaultTargetsProvider.currentRouter() }
    ) {
        self.defaults = defaults
        self.store = store
        self.currentRouter = currentRouter
        notifier = MacAlertNotifier(service: service, defaults: defaults)
        rules = MacRuleAlerts(
            store: store, service: service, defaults: defaults,
            currentDevices: { [weak self] in
                currentDevices?() ?? (self?.discovery?.discoveredDevices ?? [], self?.discovery?.networkProfile?.id)
            },
            presence: { [weak self] in self?.discovery?.presence() ?? PresenceSnapshot(lastScans: [:], now: Date()) }
        )
        if let insightService {
            notifier.writer = NotificationTextWriter(service: insightService) { [weak self] in
                self?.discovery?.isScanning ?? false
            }
        }
    }

    /// Sends target-down, recovery, latency and new-device alerts (#403) and checks the user's
    /// alert rules against the same events (#394).
    func attach(to session: MonitoringSession?, discovery: DeviceDiscoveryCoordinator?) {
        MacAlertNotifier.migrateLegacyToggles(in: defaults)
        self.discovery = discovery
        session?.onTargetDown = { [weak self] name, host, id in self?.targetWentDown(name: name, host: host, targetID: id) }
        session?.onTargetResult = { [weak self] result in self?.targetChecked(result) }
        session?.onMonitoringStopped = { [weak self] in self?.monitoringStopped() }
        session?.movedHost = { [weak self] targetID, host in self?.rules?.movedHost(forTarget: targetID, checkedAt: host) }
        session?.movedRouter = { [weak self] in self?.movedRouter(of: $0) }
        session?.joinToken = { [weak discovery] in
            discovery.map { $0.joinClock.token(for: $0.networkProfileManager.localProfile?.id) }
        }
        rules?.activeTargets = { [weak session] in session?.activeTargetIDs() ?? [] }
        discovery?.addDeviceChangeHandler { [weak self, weak discovery] events, profileID in
            self?.devicesChanged(events, devices: discovery?.discoveredDevices ?? [], networkID: profileID)
        }
    }

    /// The current router, when `target` is the starting "Gateway" and checks another one (#1141). One that a rule
    /// linked follows its device only: asked for both, it would go back and forth between them without a pause.
    func movedRouter(of target: NetworkTarget) -> String? {
        guard DefaultTargetsProvider.isStartingGateway(target), store.device(forTarget: target.id) == nil,
              let router = currentRouter(), router != target.host else { return nil }
        failing[target.id] = nil // that was the old router
        return router
    }

    func targetWentDown(name: String, host: String, targetID: UUID? = nil) {
        notifier.targetWentDown(name: name, host: host, targetID: targetID)
    }

    func targetChecked(_ result: TargetCheckOutcome) {
        var result = result
        let failed = failing.removeValue(forKey: result.targetID)
        if !result.isReachable {
            failing[result.targetID] = result.token
        } else if let failed, let discovery, discovery.isCurrent(failed), discovery.identity?.heldNetworkIDs.isEmpty != false {
            result.cameUp = true
        }
        notifier.targetChecked(result)
        rules?.handle(targetResult: result)
    }

    func monitoringStopped() {
        failing = [:]
        rules?.monitoringStopped()
    }

    func devicesChanged(_ events: [DeviceChangeEvent], devices: [LocalDevice], networkID: UUID?) {
        notifier.devicesChanged(events, devices: devices, networkID: networkID)
        rules?.handle(deviceChanges: events, devices: devices, networkID: networkID)
    }
}
