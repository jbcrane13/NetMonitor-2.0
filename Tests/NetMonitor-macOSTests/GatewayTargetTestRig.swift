import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import SwiftUI
import Testing
@preconcurrency import UserNotifications
@testable import NetMonitor_macOS

/// A monitored device that drops out and comes back at a new address is one outage that ends there
/// (#1059): the real session, dispatcher, coordinator, reconciler and rule evaluator.

/// Runs `body` on a fresh rig and closes it, also when the body throws.
@MainActor
func withRig(
    _ kind: TargetRig.Kind = .nas, routers: Set<String> = [TargetRig.home], _ body: @MainActor (TargetRig) async throws -> Void
) async throws {
    let rig = try TargetRig(kind, routers: routers)
    do {
        try await body(rig)
    } catch {
        await rig.close()
        throw error
    }
    await rig.close()
}

@MainActor
final class TargetPoster: NotificationRequestPosting {
    var requests: [UNNotificationRequest] = []
    func post(_ request: UNNotificationRequest) {
        requests.append(request)
    }
}

/// The router the Mac's IPv6 default route names, which tells networks with one subnet apart.
@MainActor
private final class Router {
    var hint = RouterHintStatus.present(RouterKey(["aaaa"]))
    var addresses: Set<String> = []
    var reads = 0

    func readAddresses() -> Set<String> {
        reads += 1
        return addresses
    }
}

/// One saved device with a monitored target and rules naming it, monitoring under way.
@MainActor
final class TargetRig {
    enum Kind { case nas, gateway, quickGateway, linkedGateway, namedGateway }
    static let home = "192.0.2.40"
    var routers: Set<String> {
        get { router.addresses }
        set { router.addresses = newValue }
    }

    let target: NetworkTarget
    let rules: AlertRuleStore
    private let router = Router()
    private let identity: NetworkIdentityController
    let session: MonitoringSession
    let coordinator: DeviceDiscoveryCoordinator
    private let alerts: MacAlertDispatcher
    private let poster = TargetPoster()
    private let checks = TargetChecks()
    private let join: NetworkJoinClock
    let paths: AsyncStream<String>.Continuation
    private let folder: URL
    private let suite = "MonitoringMovedWhileDownTests.\(UUID().uuidString)"
    private let defaults: UserDefaults
    let container: ModelContainer
    let networkID: UUID?
    private let start = Date(timeIntervalSinceNow: -3600)
    private var scans = 0

    init(_ kind: Kind, routers: Set<String>) throws {
        router.addresses = routers
        let (pathKeys, paths) = AsyncStream<String>.makeStream()
        self.paths = paths
        join = NetworkJoinClock(changes: pathKeys)
        join.networkIsCurrent = { _ in true }
        paths.yield("satisfied|wifi-en0")
        defaults = try #require(UserDefaults(suiteName: suite))
        container = try Self.makeContainer()
        let live = NetworkProfile(
            interfaceName: "en0", ipAddress: "192.0.2.10",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC000_0200, broadcastAddress: 0xC000_02FF, interfaceAddress: 0xC000_020A, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi
        )
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [live] })
        folder = FileManager.default.temporaryDirectory.appending(path: suite)
        identity = NetworkIdentityController(
            store: NetworkIdentityStore(directory: folder, defaults: defaults, legacyNetworks: { [:] }, reservedIDs: { [] }),
            clock: join, readHint: { [router] _ in router.hint }, probe: { _, _ in nil }, requestDetection: {}
        )
        manager.localNetworkIdentity = { [identity] in identity.resolveID(group: $0, defaultID: $1) }
        manager.detectLocalNetwork()
        networkID = manager.localProfile?.id
        coordinator = DeviceDiscoveryCoordinator(
            modelContext: container.mainContext, bonjourScanner: BonjourDiscoveryService(), networkProfileManager: manager,
            localInterfaces: { [] }, // No interface, so no scan starts, also when a hold ends.
            scanHistory: .forTesting(), dispatcher: DeviceEventDispatcher(), joinClock: join
        )
        coordinator.identity = identity
        session = MonitoringSession(
            modelContext: container.mainContext, anyHTTPService: checks, anyICMPService: checks, anyTCPService: checks, defaults: defaults
        )
        rules = AlertRuleStore(defaults: defaults)
        alerts = MacAlertDispatcher(
            service: NotificationService(poster: poster, defaults: defaults), store: rules, defaults: defaults,
            currentRouters: { [router] in router.readAddresses() }
        )
        alerts.attach(to: session, discovery: coordinator)

        #expect(coordinator.reconcileScan([Self.nas(at: "192.0.2.40")], profileID: networkID, now: start))
        let device = try #require(coordinator.discoveredDevices.first).id
        rules.add(AlertRule(name: "Any down", trigger: .wentOffline))
        rules.add(AlertRule(name: "Any back", trigger: .cameOnline))
        rules.add(AlertRule(name: "NAS down", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device)))
        rules.add(AlertRule(name: "NAS back", trigger: .cameOnline, conditions: AlertRuleConditions(deviceID: device)))
        target = NetworkTarget(name: kind == .nas ? "NAS" : "Gateway", host: Self.home, targetProtocol: .icmp,
                               checkInterval: [.nas, .quickGateway].contains(kind) ? 0.05 : 30)
        container.mainContext.insert(target)
        if [.gateway, .linkedGateway, .namedGateway].contains(kind) {
            container.mainContext.insert(NetworkTarget(
                name: "Example DNS", host: "192.0.2.53", targetProtocol: .icmp, isEnabled: false,
                createdAt: target.createdAt - (kind == .namedGateway ? 5 : 0)
            ))
        }
        try container.mainContext.save()
        if [.nas, .linkedGateway].contains(kind) { rules.link(target: target.id, to: device) }
        if kind == .quickGateway { session.routers = { [router] _ in router.readAddresses() } }
        session.startMonitoring()
    }

    static func makeContainer() throws -> ModelContainer {
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self, LocalDevice.self])
        return try ModelContainer(for: schema, configurations: ModelConfiguration(
            UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none
        ))
    }

    /// A scan, five minutes after the last, that finds the same device, by its MAC, at `address`.
    func scanFindsTheDevice(at address: String) throws {
        scans += 1
        let applied = coordinator.reconcileScan([Self.nas(at: address)], profileID: networkID, now: start + Double(scans) * 300)
        try #require(applied)
        try #require(coordinator.discoveredDevices.map(\.ipAddress) == [address], "the same row, at its new address")
    }

    /// A scan finds the device at its new address. The check under way is of the old one: it isn't recorded, and the
    /// target follows its device.
    func deviceMoves() async throws {
        try scanFindsTheDevice(at: "192.0.2.50")
        try await answer(up: false)
        try #require(target.host == "192.0.2.50")
    }

    /// The IPv6 default route names another router, and the app reads it as it does before saving a scan.
    func anotherRouterIsNoticed() throws {
        router.hint = .present(RouterKey(["bbbb"]))
        try #require(!identity.authorizes(#require(networkID)))
    }

    /// A changed path or a wake.
    func networkChanges() {
        join.noteResume()
    }

    /// A path update with nothing changed: another app was installed, or macOS restarted one of its services.
    func pathIsReportedAgain() {
        join.generation.advance()
    }

    /// What the app does once a changed path has settled. The first router is there, again if it was gone.
    func appDetectsTheNetwork() {
        router.hint = .present(RouterKey(["aaaa"]))
        coordinator.networkProfileManager.detectLocalNetwork()
    }

    /// How many readings the graph has, or nil when no result is shown.
    var shown: Int? {
        session.latestMeasurement(for: target.id) == nil ? nil : session.recentLatencies[target.id]?.count ?? 0
    }

    /// Whether a page that shows the graph is told of a change while `body` runs.
    func openPageIsTold(_ body: () async throws -> Void) async rethrows -> Bool {
        let told = Locked(false)
        withObservationTracking { _ = session.recentLatencies } onChange: { told.with { $0 = true } }
        try await body()
        return told.with { $0 }
    }

    /// Answers the target's held check; returns once its next check is held.
    func answer(up: Bool, latency: Double = 10) async throws {
        try await waitForCheck()
        await checks.answer(up: up, latency: latency)
        try await waitForCheck()
    }

    func step(up: Bool) async throws {
        try await waitForCheck()
        let last = session.latestResults[target.id], before = router.reads
        await checks.answer(up: up)
        try await HostedWindow.waitUntil("The check finished") {
            router.reads != before || session.latestResults[target.id] !== last
        }
    }

    /// Stops with a check under way, which is dropped, and starts on a network that doesn't have the device.
    func restartOnAnotherNetwork() async throws {
        await stop()
        try joinAnotherNetwork()
        session.startMonitoring()
    }

    /// Another network with the same subnet, which doesn't have the device.
    func joinAnotherNetwork(router address: String? = nil) throws {
        if let address { routers = [address] }
        networkChanges()
        try showAnotherNetwork()
    }

    /// The rows of another network are loaded, which don't have the device.
    func showAnotherNetwork() throws {
        try #require(coordinator.reconcileScan([bystander], profileID: UUID(), now: start + 600))
    }

    /// Stops with a check under way, which is dropped.
    func stop() async {
        session.stopMonitoring()
        await checks.answer(up: true)
    }

    func start() async throws {
        session.startMonitoring()
        try await waitForCheck()
    }

    private var bystander: LocalDiscoveredDevice {
        LocalDiscoveredDevice(ipAddress: "192.0.2.60", macAddress: "02:00:00:00:00:60", hostname: "example-tv")
    }

    /// Four scans, six minutes apart, that miss the device.
    func scanWithoutTheDeviceUntilItIsOffline() throws {
        for number in 1 ... 4 {
            try #require(coordinator.reconcileScan([bystander], profileID: networkID, now: start + Double(number) * 360))
        }
    }

    func scanFindsItBack(at address: String) throws {
        try #require(coordinator.reconcileScan([Self.nas(at: address), bystander], profileID: networkID, now: start + 1800))
    }

    /// The titles posted since the last call, sorted.
    func posted() -> [String] {
        defer { poster.requests = [] }
        return poster.requests.map(\.content.title).sorted()
    }

    func close() async {
        #expect(!coordinator.isScanning, "these tests never scan")
        paths.finish()
        // Started before the held check is released, so it waits for the loop that holds it.
        let stopped = Task { await session.stopMonitoringAndWait() }
        await checks.releaseAll()
        await stopped.value
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    func waitForCheck() async throws {
        try await checks.waitForCheck()
    }

    private static func nas(at address: String) -> LocalDiscoveredDevice {
        LocalDiscoveredDevice(ipAddress: address, macAddress: "02:00:00:00:00:40", hostname: "example-nas")
    }
}

/// Holds each check until the test answers it.
actor TargetChecks: NetMonitor_macOS.NetworkMonitorService {
    private var waiting: CheckedContinuation<Double?, Never>?
    private var isClosed = false

    func waitForCheck() async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while waiting == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(waiting != nil, "no check is under way")
    }

    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        let latency = isClosed ? 10 : await withCheckedContinuation { waiting = $0 }
        return MeasurementResult(targetID: request.id, timestamp: Date(), latency: latency, isReachable: latency != nil, errorMessage: nil)
    }

    func answer(up: Bool, latency: Double = 10) {
        waiting?.resume(returning: up ? latency : nil)
        waiting = nil
    }

    func releaseAll() {
        isClosed = true
        answer(up: true)
    }
}
