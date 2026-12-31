import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import Testing
@preconcurrency import UserNotifications
@testable import NetMonitor_macOS

/// A monitored device that drops out and comes back at a new address is one outage that ends there
/// (#1059): the real session, dispatcher, coordinator, reconciler and rule evaluator.
@Suite("A monitored device back at a new address (#1059)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct MonitoringMovedWhileDownTests {
    private let down = ["Any down", "NAS down", "Target Down"]
    private let back = ["Any back", "NAS back", "Target Recovered"]

    @Test func aShortOutageEndsAtTheNewAddressAndTheNextOneAlerts() async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            #expect(rig.posted() == down, "the first outage")

            try await rig.deviceMoves()
            try await rig.answer(up: true)
            #expect(rig.posted() == back, "back at the new address")

            try await rig.answer(up: false)
            #expect(rig.posted() == down, "the next outage")
        }
    }

    /// A failure at the new address is reported as `main` always has: "Target Down" again, for that address.
    @Test func aNewAddressThatFailsFirstIsReportedDownThereAndThenBack() async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            #expect(rig.posted() == down)

            try await rig.deviceMoves()
            try await rig.answer(up: false)
            #expect(rig.posted() == ["Target Down"])

            try await rig.answer(up: true)
            #expect(rig.posted() == back)
        }
    }

    /// Another saved network is shown when the new address fails, so the device isn't in the rows. A rule for that
    /// address has nothing else to go by than this first failure.
    @Test func aRuleForTheNewAddressAlertsWhileAnotherNetworkIsShown() async throws {
        try await withRig { rig in
            rig.rules.add(AlertRule(name: "Address down", trigger: .wentOffline, conditions: AlertRuleConditions(device: "192.0.2.50")))
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            #expect(rig.posted() == down)

            try await rig.deviceMoves()
            try rig.showAnotherNetwork()
            try await rig.answer(up: false)
            #expect(rig.posted() == ["Address down", "Any down", "Target Down"])
        }
    }

    /// Monitoring stopped before the first check at the new address, then started on another network with
    /// the same subnet: another host has the address there, or none does. It isn't the device's outage.
    @Test(arguments: [true, false])
    func aStopForgetsTheOutageTheTargetMovedWith(up: Bool) async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            try await rig.deviceMoves()
            #expect(rig.posted() == down)

            try await rig.restartOnAnotherNetwork()
            try await rig.answer(up: up)
            #expect(rig.posted() == (up ? [] : ["Any down", "Target Down"]))
        }
    }

    /// The same without a stop: the network changes between the scan that finds the device and the first check there.
    @Test(arguments: [true, false])
    func anotherNetworkDoesNotGetTheOutage(up: Bool) async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            try await rig.deviceMoves()
            #expect(rig.posted() == down)

            try rig.joinAnotherNetwork()
            try await rig.answer(up: up)
            #expect(rig.posted() == (up ? [] : ["Any down", "Target Down"]))
        }
    }

    /// The same with no path update: the app has noticed another router, and holds the old network's rows (#628).
    @Test(arguments: [true, false])
    func anotherRouterDoesNotGetTheOutage(up: Bool) async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            try await rig.deviceMoves()
            #expect(rig.posted() == down)

            try rig.anotherRouterIsNoticed()
            try await rig.answer(up: up)
            #expect(rig.posted() == (up ? [] : ["Target Down"]))
        }
    }

    /// The network changes, or the Mac wakes, while the check that fails is still under way: that failure may be of the
    /// time before, so an answer at the new address is no recovery.
    @Test(arguments: [true, false])
    func aCheckTheNetworkChangedDuringDoesNotCount(up: Bool) async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            rig.networkChanges() // the next check is already under way
            try await rig.answer(up: false)
            #expect(rig.posted() == down)

            try await rig.deviceMoves()
            try await rig.answer(up: up)
            #expect(rig.posted() == (up ? [] : ["Target Down"]))
        }
    }

    /// The next check runs wholly after the change and fails too: that outage ends at the new address.
    @Test func aCheckThatFailsAfterAWakeStillCounts() async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            rig.networkChanges() // the next check is already under way
            try await rig.answer(up: false)
            try await rig.answer(up: false)
            #expect(rig.posted() == down)

            try await rig.deviceMoves()
            try await rig.answer(up: true)
            #expect(rig.posted() == back)
        }
    }

    /// Monitoring stopped before the device came back, and a scan reported it back meanwhile. That outage is
    /// over: an answer at the new address is no second recovery, and a failure there is a new outage.
    @Test(arguments: [true, false])
    func anOutageAScanEndedWhileStoppedIsOver(up: Bool) async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            #expect(rig.posted() == down)

            await rig.stop()
            try rig.scanWithoutTheDeviceUntilItIsOffline()
            _ = rig.posted()
            try rig.scanFindsItBack(at: "192.0.2.50")
            #expect(rig.posted() == ["Any back", "NAS back"], "the scan reports the recovery")

            try await rig.start()
            try await rig.answer(up: true) // the old address: not recorded, the target follows its device
            #expect(rig.target.host == "192.0.2.50")
            try await rig.answer(up: up)
            #expect(rig.posted() == (up ? [] : down))
        }
    }

    @Test func aDeviceThatMovesWhileUpHasNothingToRecoverFrom() async throws {
        try await withRig { rig in
            try await rig.answer(up: true)

            try rig.scanFindsTheDevice(at: "192.0.2.50")
            try await rig.answer(up: true)
            #expect(rig.target.host == "192.0.2.50")
            try await rig.answer(up: true)

            #expect(rig.posted().isEmpty)
        }
    }
}

/// The "Gateway" target the app adds at first launch follows the router of the network the Mac is on (#1141). At home
/// the router is the rig's device, at `Rig.home`.
@Suite("The Gateway target follows the router (#1141)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct GatewayTargetTests {
    private let away = "198.51.100.1"
    private let down = ["Any down", "NAS down", "Target Down"]

    /// Another device can answer at the old address too, so an answer is dropped like a failure.
    @Test(arguments: [true, false]) func aCheckOfTheOldRouterIsDropped(up: Bool) async throws {
        try await withRig(.gateway) { rig in
            try await rig.step(up: true)
            #expect(rig.graph == [10])

            try rig.joinAnotherNetwork(router: away)
            try await rig.step(up: up)
            #expect(rig.posted().isEmpty)
            #expect(await rig.checkedHost == away)
            #expect(rig.restarted, "checked there at its next turn")
            #expect(rig.graph.isEmpty)
            #expect(rig.target.host == Rig.home, "the saved address stays")
            #expect(rig.session.isElsewhere(rig.target))
        }
    }

    @Test func aNewRouterThatFailsIsReportedDownOnce() async throws {
        try await withRig(.gateway) { rig in
            try rig.joinAnotherNetwork(router: away)
            try await rig.step(up: true)
            try await rig.step(up: false)
            #expect(rig.bodies().filter { $0.contains(away) }.count == 1)
            try await rig.step(up: false)
            #expect(rig.posted().isEmpty)
        }
    }

    /// Leaving home, a check fails before another router is known. That outage ends at home, not at the other router,
    /// or the rules would keep silent about the home router's next one.
    @Test func anOutageEndsAtTheRouterItBeganAt() async throws {
        try await withRig(.gateway) { rig in
            try await rig.step(up: true)
            rig.router = nil
            try await rig.step(up: false)
            #expect(rig.posted() == down)

            try rig.joinAnotherNetwork(router: away)
            try await rig.step(up: false)
            try await rig.step(up: true)
            #expect(rig.posted().isEmpty, "nothing was down there")

            rig.router = Rig.home
            try await rig.step(up: true)
            #expect(rig.restarted, "checked at its next turn: the home devices load first")
            try rig.scanFindsTheDevice(at: Rig.home)
            try await rig.step(up: true)
            #expect(rig.posted() == ["Any back", "NAS back", "Target Recovered"])
            try await rig.step(up: false)
            #expect(rig.posted() == down)

            try rig.joinAnotherNetwork(router: away)
            try await rig.step(up: false)
            try await rig.step(up: false)
            #expect(rig.posted() == ["Any down", "Target Down"], "the other router ran when the Mac left it")

            rig.router = Rig.home
            try rig.scanFindsTheDevice(at: Rig.home)
            try await rig.step(up: true)
            try await rig.step(up: false)
            #expect(rig.posted().isEmpty, "the home router is still down: the same outage")
            try await rig.step(up: true)
            #expect(rig.posted() == ["Any back", "NAS back", "Target Recovered"])
            try await rig.step(up: false)
            #expect(rig.posted() == down)
        }
    }

    /// At another network with home's subnet, the app can show the home devices for as long as the Mac is there: while it
    /// asks which network this is, or because without IPv6 it can't tell them apart. The router there is none of them.
    @Test(arguments: [true, false]) func aRouterAtAHomeDevicesAddressIsNotThatDevice(noticed: Bool) async throws {
        try await withRig(.gateway, gateway: "192.0.2.1") { rig in
            try await rig.step(up: true)
            rig.networkChanges()
            if noticed { try rig.anotherRouterIsNoticed() }
            rig.router = Rig.home // the NAS's address
            try await rig.step(up: false)
            try await rig.step(up: false)
            #expect(rig.posted() == ["Any down", "Target Down"])

            rig.router = "192.0.2.1"
            try await rig.step(up: true)
            try await rig.step(up: true)
            try rig.scanWithoutTheDeviceUntilItIsOffline()
            #expect(rig.posted().contains("NAS down"), "the NAS's own outage")
        }
    }

    @Test func aSlowRouterIsReportedAlsoAfterAnotherSlowOne() async throws {
        try await withRig(.gateway) { rig in
            rig.rules.add(AlertRule(name: "Slow", trigger: .latencyAbove(milliseconds: 5)))
            try await rig.step(up: true)
            #expect(rig.posted() == ["Slow"])
            for router in [away, Rig.home] {
                try rig.joinAnotherNetwork(router: router)
                try await rig.step(up: true)
                try await rig.step(up: true)
                #expect(rig.posted() == ["Slow"])
            }
        }
    }

    /// Nothing is known of either router yet, so there is no turn to wait for.
    @Test func startedOnAnotherNetworkItChecksTheRouterThereAtOnce() async throws {
        try await withRig(.gateway, router: away) { rig in
            try await rig.step(up: true)
            #expect(await rig.checkedHost == away)
            #expect(rig.graph == [10])
        }
    }

    /// The same when nothing told the app of the change in between: the dispatcher still has the failure (#1059).
    @Test func anotherRoutersAnswerIsNoRecovery() async throws {
        try await withRig(.gateway) { rig in
            try await rig.step(up: false, restarts: false)
            #expect(rig.posted() == down)
            rig.router = away
            let host = try #require(rig.session.movedRouter?(rig.target, Rig.home))
            rig.alerts.targetChecked(TargetCheckOutcome(
                targetID: rig.target.id, name: "Gateway", host: host, isReachable: true, latency: 10, wentDown: false, cameUp: false, token: nil
            ))
            #expect(rig.posted().isEmpty)
        }
    }

    /// A "Gateway" that a rule linked follows its device only, and any stays while no router is found.
    @Test(arguments: [true, false]) func aLinkedGatewayAndOneWithoutARouterStay(linked: Bool) async throws {
        try await withRig(linked ? .linkedGateway : .gateway) { rig in
            rig.router = linked ? away : nil
            try await rig.step(up: true)
            #expect(await rig.checkedHost == Rig.home)
            #expect(rig.graph == [10])
        }
    }

    /// The app adds all its targets at once. The user can name a device "Gateway" and add it, but only by itself.
    @Test func onlyTheTargetOfTheFirstLaunchFollows() throws {
        let first = try #require(DefaultTargetsProvider.defaultTargets.first)
        let container = try Rig.container()
        func follows(addedAfter wait: TimeInterval = 0, _ change: (NetworkTarget) -> Void = { _ in }) throws -> Bool {
            let context = ModelContext(container)
            let target = NetworkTarget(name: first.name, host: Rig.home, targetProtocol: first.protocol, checkInterval: first.interval, timeout: 3)
            change(target)
            context.insert(target)
            context.insert(NetworkTarget(name: "Example DNS", host: "192.0.2.53", targetProtocol: .icmp, createdAt: target.createdAt - wait))
            return DefaultTargetsProvider.isStartingGateway(target)
        }
        #expect(try follows())
        #expect(try !follows(addedAfter: 5))
        #expect(try !follows { $0.name = "gateway" })
        #expect(try !follows { $0.targetProtocol = .tcp })
        #expect(try !follows { $0.port = 80 })
        #expect(try !follows { $0.checkInterval = 5 })
        #expect(try !follows { $0.timeout = 5 })
    }

    @Test func onlyARouterOnTheMacsOwnNetworkCounts() {
        func network(_ name: String, _ address: String) -> NetworkProfile {
            let ip = NetworkUtilities.ipv4ToUInt32(address) ?? 0
            return NetworkProfile(interfaceName: name, ipAddress: address, network: NetworkUtilities.IPv4Network(
                networkAddress: ip & 0xFFFF_FF00, broadcastAddress: ip | 0xFF, interfaceAddress: ip, netmask: 0xFFFF_FF00
            ), connectionType: .ethernet)
        }
        let networks = [network("en0", "192.0.2.10"), network("en7", "198.51.100.10"), network("utun4", "203.0.113.10")]
        func router(_ routed: String?, _ routes: [String: String]) -> String? {
            DefaultTargetsProvider.currentRouter(routed: routed, routerOf: { routes[$0] }, networks: networks)
        }
        let routes = ["en0": "192.0.2.1", "en7": away, "utun4": "203.0.113.1"]
        #expect(router("192.0.2.1", routes) == "192.0.2.1")
        #expect(router(away, routes) == away, "Ethernet beside Wi-Fi")
        #expect(router("203.0.113.1", routes) == nil, "a VPN's")
        #expect(router("192.0.2.254", ["utun4": "192.0.2.254"]) == nil, "a VPN's with an address of the Wi-Fi network")
        #expect(router("192.0.2.254", ["en7": "192.0.2.254"]) == nil, "outside that interface's own network")
        #expect(router(nil, routes) == nil)
        for name in ["bridge0", "vlan0", "bond0"] {
            #expect(DefaultTargetsProvider.currentRouter(routed: away, routerOf: { _ in away }, networks: [network(name, "198.51.100.10")]) == away)
        }
    }
}

// MARK: - Rig

/// Runs `body` on a fresh rig and closes it, also when the body throws.
@MainActor
private func withRig(
    _ kind: Rig.Kind = .nas, gateway: String = Rig.home, router: String? = nil, _ body: @MainActor (Rig) async throws -> Void
) async throws {
    let rig = try Rig(kind, gateway: gateway, router: router ?? gateway)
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
private final class Rig {
    /// The device's own target, the "Gateway" of the first launch, or that one linked to the device by a rule.
    enum Kind { case nas, gateway, linkedGateway }
    static let home = "192.0.2.40"
    /// The Mac's router.
    var router: String?
    let target: NetworkTarget
    let rules: AlertRuleStore
    private let routerHint = Router()
    private let identity: NetworkIdentityController
    let session: MonitoringSession
    private let coordinator: DeviceDiscoveryCoordinator
    let alerts: MacAlertDispatcher
    private let poster = Poster()
    let checks = HeldChecks()
    private let join = NetworkJoinClock.forTests
    private let folder: URL
    private let suite = "MonitoringMovedWhileDownTests.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let container: ModelContainer
    private let networkID: UUID?
    private let start = Date(timeIntervalSinceNow: -3600)
    private var scans = 0

    init(_ kind: Kind, gateway: String, router: String) throws {
        self.router = router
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
        let current = CurrentRouter()
        alerts = MacAlertDispatcher(
            service: NotificationService(poster: poster, defaults: defaults), store: rules, defaults: defaults,
            currentRouter: { current.rig?.askedForTheRouter() }
        )
        alerts.attach(to: session, discovery: coordinator)

        #expect(coordinator.reconcileScan([Self.nas(at: "192.0.2.40")], profileID: networkID, now: start))
        let device = try #require(coordinator.discoveredDevices.first).id
        rules.add(AlertRule(name: "Any down", trigger: .wentOffline))
        rules.add(AlertRule(name: "Any back", trigger: .cameOnline))
        rules.add(AlertRule(name: "NAS down", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device)))
        rules.add(AlertRule(name: "NAS back", trigger: .cameOnline, conditions: AlertRuleConditions(deviceID: device)))
        target = kind == .nas
            ? NetworkTarget(name: "NAS", host: "192.0.2.40", targetProtocol: .icmp, checkInterval: 0.05)
            : NetworkTarget(name: "Gateway", host: gateway, targetProtocol: .icmp, checkInterval: 30, timeout: 3)
        container.mainContext.insert(target)
        // The first launch adds "Gateway" with others. This one isn't checked.
        container.mainContext.insert(NetworkTarget(name: "Example DNS", host: "192.0.2.53", targetProtocol: .icmp, isEnabled: false))
        try container.mainContext.save()
        if kind != .gateway {
            rules.link(target: target.id, to: device)
        }
        current.rig = self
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

    /// A scan finds the device at its new address. The check under way is of the old one: it isn't recorded, and the
    /// target follows its device.
    func deviceMoves() async throws {
        try scanFindsTheDevice(at: "192.0.2.50")
        try await answer(up: false)
        try #require(target.host == "192.0.2.50")
    }

    /// The IPv6 default route names another router, and the app reads it as it does before saving a scan.
    func anotherRouterIsNoticed() throws {
        routerHint.hint = .present(RouterKey(["bbbb"]))
        try #require(!identity.authorizes(#require(networkID)))
    }

    /// A path update or a wake.
    func networkChanges() {
        join.generation.advance()
    }

    /// Answers the target's held check; returns once its next check is held.
    func answer(up: Bool) async throws {
        try await waitForCheck()
        await checks.answer(up: up)
        try await waitForCheck()
    }

    /// Answers the held check; returns once the next one is held. A "Gateway" sleeps for 30 s, also when it moved, so
    /// monitoring restarts; any other that moved is checked again by itself.
    func step(up: Bool, restarts: Bool = true) async throws {
        try await waitForCheck()
        let last = session.latestResults[target.id], before = asked
        await checks.answer(up: up)
        let deadline = ContinuousClock.now + .seconds(20)
        var turns = 0 // since the check ended: one that starts at once is held long before the last
        while await !checks.isHolding, turns < 30, session.latestResults[target.id] == nil || session.latestResults[target.id] === last {
            try #require(ContinuousClock.now < deadline, "the answer changed nothing")
            try await Task.sleep(for: .milliseconds(10))
            turns += asked == before ? 0 : 1
        }
        guard restarts else { return }
        restarted = await !checks.isHolding
        if restarted {
            session.stopMonitoring()
            session.startMonitoring()
        }
        try await waitForCheck()
    }

    func askedForTheRouter() -> String? {
        asked += 1
        return router
    }

    /// Counts the checks of a "Gateway" that ended.
    private var asked = 0

    /// Whether the last step had to restart monitoring to get the next check.
    private(set) var restarted = false
    var graph: [Double] { session.recentLatencies[target.id] ?? [] }
    var checkedHost: String? { get async { await checks.host } }

    /// The texts posted since the last call.
    func bodies() -> [String] {
        defer { poster.requests = [] }
        return poster.requests.map(\.content.body)
    }

    func joinAnotherNetwork(router address: String) throws {
        router = address
        try joinAnotherNetwork()
    }

    /// Stops with a check under way, which is dropped, and starts on a network that doesn't have the device.
    func restartOnAnotherNetwork() async throws {
        await stop()
        try joinAnotherNetwork()
        session.startMonitoring()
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
        // Started before the held check is released, so it waits for the loop that holds it.
        let stopped = Task { await session.stopMonitoringAndWait() }
        await checks.releaseAll()
        await stopped.value
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func waitForCheck() async throws {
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
private final class CurrentRouter {
    weak var rig: Rig?
}

/// Holds each check until the test answers it.
private actor HeldChecks: NetMonitor_macOS.NetworkMonitorService {
    private var waiting: CheckedContinuation<Bool, Never>?
    private var isClosed = false
    /// The address of the last check.
    private(set) var host: String?

    var isHolding: Bool {
        waiting != nil
    }

    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        host = request.host
        let up = isClosed ? true : await withCheckedContinuation { waiting = $0 }
        return MeasurementResult(targetID: request.id, timestamp: Date(), latency: up ? 10 : nil, isReachable: up, errorMessage: nil)
    }

    func answer(up: Bool) {
        waiting?.resume(returning: up)
        waiting = nil
    }

    func releaseAll() {
        isClosed = true
        answer(up: true)
    }
}
