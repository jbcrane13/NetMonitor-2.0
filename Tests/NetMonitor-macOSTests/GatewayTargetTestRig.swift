import Foundation
import SwiftData
import Testing
import UserNotifications
import NetMonitorCore
import NetworkScanKit
@testable import NetMonitor_macOS

/// Runs `body` on a fresh rig and closes it, also when the body throws.
@MainActor
func withGatewayRig(
    _ kind: GatewayTargetRig.Kind, routers: Set<String> = [GatewayTargetRig.home], _ body: @MainActor (GatewayTargetRig) async throws -> Void
) async throws {
    let rig = try GatewayTargetRig(kind, routers: routers)
    do {
        try await body(rig)
    } catch {
        await rig.close()
        throw error
    }
    await rig.close()
}

@MainActor
private final class Poster: NotificationRequestPosting {
    var requests: [UNNotificationRequest] = []
    func post(_ request: UNNotificationRequest) {
        requests.append(request)
    }
}

/// The router the Mac's IPv6 default route names, which tells networks with one subnet apart.
@MainActor
private final class Router {
    var hint = RouterHintStatus.present(RouterKey(["aaaa"]))
}

/// One saved device with a monitored target and rules naming it, monitoring under way.
@MainActor
final class GatewayTargetRig {
    enum Kind { case gateway, quickGateway, linkedGateway, namedGateway }
    static let home = "192.0.2.40"
    /// The routers of the networks the Mac is on.
    var routers: Set<String>
    let target: NetworkTarget
    let rules: AlertRuleStore
    private let routerHint = Router()
    private let identity: NetworkIdentityController
    let session: MonitoringSession
    private let coordinator: DeviceDiscoveryCoordinator
    private let alerts: MacAlertDispatcher
    private let poster = Poster()
    private let checks = HeldChecks()
    private let join = NetworkJoinClock.forTests
    private let folder: URL
    private let suite = "GatewayTargetTests.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let container: ModelContainer
    let networkID: UUID?
    let deviceID: UUID
    private let start = Date(timeIntervalSinceNow: -3600)
    private var scans = 0

    init(_ kind: Kind, routers: Set<String>) throws {
        self.routers = routers
        defaults = try #require(UserDefaults(suiteName: suite))
        container = try Self.container()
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
            clock: join, readHint: { [routerHint] _ in routerHint.hint }, probe: { _, _ in nil }, requestDetection: {}
        )
        manager.localNetworkIdentity = { [identity] in identity.resolveID(group: $0, defaultID: $1) }
        manager.detectLocalNetwork()
        networkID = manager.localProfile?.id
        coordinator = DeviceDiscoveryCoordinator(
            modelContext: container.mainContext, bonjourScanner: BonjourDiscoveryService(), networkProfileManager: manager,
            localInterfaces: { [] }, // so nothing here can start a real scan
            scanHistory: .forTesting(), dispatcher: DeviceEventDispatcher(), joinClock: join
        )
        coordinator.identity = identity
        session = MonitoringSession(
            modelContext: container.mainContext, anyHTTPService: checks, anyICMPService: checks, anyTCPService: checks, defaults: defaults
        )
        rules = AlertRuleStore(defaults: defaults)
        let current = CurrentRig()
        alerts = MacAlertDispatcher(
            service: NotificationService(poster: poster, defaults: defaults), store: rules, defaults: defaults,
            currentRouters: { current.rig?.askedForTheRouters() ?? [] }
        )
        alerts.attach(to: session, discovery: coordinator)

        #expect(coordinator.reconcileScan([Self.nas(at: "192.0.2.40")], profileID: networkID, now: start))
        deviceID = try #require(coordinator.discoveredDevices.first).id
        rules.add(AlertRule(name: "Any down", trigger: .wentOffline))
        rules.add(AlertRule(name: "Any back", trigger: .cameOnline))
        rules.add(AlertRule(name: "NAS down", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: deviceID)))
        rules.add(AlertRule(name: "NAS back", trigger: .cameOnline, conditions: AlertRuleConditions(deviceID: deviceID)))
        target = NetworkTarget(
            name: "Gateway", host: Self.home, targetProtocol: .icmp, checkInterval: kind == .quickGateway ? 0.05 : 30, timeout: 3
        )
        container.mainContext.insert(target)
        // The first launch adds "Gateway" with others. This one isn't checked.
        let other = NetworkTarget(name: "Example DNS", host: "192.0.2.53", targetProtocol: .icmp, isEnabled: false)
        other.createdAt = target.createdAt - (kind == .namedGateway ? 5 : 0)
        container.mainContext.insert(other)
        try container.mainContext.save()
        if kind == .linkedGateway {
            rules.link(target: target.id, to: deviceID)
        }
        current.rig = self
        if kind == .quickGateway { // the app knows "Gateway" by its 30 s
            session.routers = { [weak self] _ in self?.routers ?? [] }
        }
        session.startMonitoring()
    }

    static func container() throws -> ModelContainer {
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

    /// A path update or a wake.
    func networkChanges() {
        join.noteResume()
    }

    /// Answers the target's held check; returns once its next check is held.
    func answer(up: Bool, latency: Double = 10) async throws {
        try await waitForCheck()
        await checks.answer(up: up, latency: latency)
        try await waitForCheck()
    }

    /// Answers a "Gateway"'s first check; returns once it has ended. The next one is 30 s later.
    func step(up: Bool) async throws {
        try await waitForCheck()
        let last = session.latestResults[target.id], before = asked
        await checks.answer(up: up)
        // It ends with a new result, or with the question where the Mac is.
        try await HostedWindow.waitUntil("The check finished") {
            asked != before || session.latestResults[target.id] !== last
        }
    }

    func askedForTheRouters() -> Set<String> {
        asked += 1
        return routers
    }

    /// How often the app asked for the routers.
    private var asked = 0

    func joinAnotherNetwork(router address: String) throws {
        routers = [address]
        try joinAnotherNetwork()
    }

    /// Another network with the same subnet, which doesn't have the device.
    func joinAnotherNetwork() throws {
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
        // Started before the held check is released, so it waits for the loop that holds it.
        let stopped = Task { await session.stopMonitoringAndWait() }
        await checks.releaseAll()
        await stopped.value
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    func waitForCheck() async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while await !checks.isHolding, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await checks.isHolding, "no check is under way")
    }

    private static func nas(at address: String) -> LocalDiscoveredDevice {
        LocalDiscoveredDevice(ipAddress: address, macAddress: "02:00:00:00:00:40", hostname: "example-nas")
    }
}

/// Lets the dispatcher ask a rig that is still being made.
@MainActor
private final class CurrentRig {
    weak var rig: GatewayTargetRig?
}

/// Holds each check until the test answers it.
private actor HeldChecks: NetMonitor_macOS.NetworkMonitorService {
    private var waiting: CheckedContinuation<Double?, Never>?
    private var isClosed = false

    var isHolding: Bool {
        waiting != nil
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
