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

/// The "Gateway" target the app adds at first launch is the home router. At another network it doesn't answer because the
/// Mac is away, and that is no outage (#1141). At home the router is the rig's device, at `Rig.home`.
@Suite("The Gateway target away from its network (#1141)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct GatewayTargetTests {
    private let away = "198.51.100.1"
    private let down = ["Any down", "NAS down", "Target Down"]
    private let back = ["Any back", "NAS back", "Target Recovered"]

    @Test func itIsNotDownAtAnotherNetwork() async throws {
        try await withRig(.quickGateway) { rig in
            try await rig.answer(up: true)
            try rig.joinAnotherNetwork(router: away)
            for _ in 1 ... 3 { // the first of these checks began at home
                try await rig.answer(up: false)
                #expect(rig.posted().isEmpty)
                #expect(rig.session.latestResults.isEmpty, "no warning in the menu bar, and not \"Offline\" in its list")
            }

            rig.routers = [Rig.home]
            try rig.scanFindsTheDevice(at: Rig.home)
            try await rig.answer(up: false)
            #expect(rig.posted().isEmpty, "a check that began at the other network")
            try await rig.answer(up: true)
            #expect(rig.posted().isEmpty, "nothing was down")
            try await rig.answer(up: false)
            #expect(rig.posted() == down, "a real outage at home")
        }
    }

    @Test func itIsNotDownWhenMonitoringStartsAtAnotherNetwork() async throws {
        try await withRig(.gateway, router: away) { rig in
            try await rig.step(up: false)
            #expect(rig.posted().isEmpty)
            #expect(rig.session.latestResults.isEmpty)
        }
    }

    /// Leaving home, a check fails before another router is known. That outage goes on or ends at home, or the rules would
    /// keep silent about the next one. Stopping and starting away changes nothing.
    @Test(arguments: [true, false]) func anOutageFromHomeGoesOnOrEndsAtHome(restarted: Bool) async throws {
        try await withRig(.quickGateway) { rig in
            try await rig.answer(up: true)
            for _ in 1 ... 2 {
                rig.routers = []
                try await rig.answer(up: false)
                #expect(rig.posted() == down)

                try rig.joinAnotherNetwork(router: away)
                try await rig.answer(up: false)
                if restarted {
                    await rig.stop()
                    try await rig.start()
                }
                try await rig.answer(up: false)
                #expect(rig.posted().isEmpty)
                #expect(rig.session.latestResults.isEmpty)

                rig.routers = [Rig.home]
                try rig.scanFindsTheDevice(at: Rig.home)
                try await rig.answer(up: false) // began at the other network
                try await rig.answer(up: false)
                #expect(rig.posted().isEmpty, "the same outage")
                try await rig.answer(up: true)
                #expect(rig.posted() == back)
            }
        }
    }

    /// Clear All Data can fail and leave the target. Its old result isn't read after that, but the outage that rules hold ends.
    @Test func aForgottenResultDoesNotComeBack() async throws {
        try await withRig(.quickGateway) { rig in
            try await rig.answer(up: false)
            rig.routers = [away]
            try await rig.answer(up: false)
            #expect(rig.posted() == down)

            await rig.stop()
            rig.session.forgetResults()
            rig.routers = [Rig.home]
            try await rig.start()
            try await rig.answer(up: true)
            #expect(rig.posted() == ["Any back", "NAS back"])
            try await rig.answer(up: false)
            #expect(rig.posted() == down)
        }
    }

    /// The same when the trip begins after that. It ends a slow spell too.
    @Test(arguments: [true, false]) func aTripAfterAFailedClearCounts(slow: Bool) async throws {
        try await withRig(.quickGateway) { rig in
            try await rig.answer(up: slow, latency: 600)
            await rig.stop()
            rig.session.forgetResults()
            rig.routers = [away]
            try await rig.start()
            try await rig.answer(up: false)
            _ = rig.posted()

            rig.routers = [Rig.home]
            try await rig.answer(up: true, latency: 600)
            #expect(rig.posted() == (slow ? ["High Latency Detected"] : ["Any back", "High Latency Detected", "NAS back"]))
            try await rig.answer(up: false)
            #expect(rig.posted() == down)
        }
    }

    /// The home router can be reached from the network of a second router behind it. An outage there counts, as it always has.
    @Test func whereItsAddressAnswersAFailureIsAnOutage() async throws {
        try await withRig(.quickGateway) { rig in
            try await rig.answer(up: true)
            rig.routers = [away]
            try await rig.answer(up: true)
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            #expect(rig.posted() == down)
            try await rig.answer(up: true)
            #expect(rig.posted() == back)

            rig.routers = ["203.0.113.1"]
            try await rig.answer(up: false)
            #expect(rig.posted().isEmpty, "it hasn't answered at this network")

            rig.routers = [Rig.home]
            try await rig.answer(up: false) // began at the other network
            try await rig.answer(up: true)
            rig.routers = [away]
            try await rig.answer(up: false)
            #expect(rig.posted() == down, "it answered here before the last visit home")
        }
    }

    /// A check with retries can begin at one network and end at another. Its answer proves nothing about either, and its
    /// failure doesn't count if the address hasn't answered at one of them.
    @Test func aCheckDuringAMoveProvesNothing() async throws {
        try await withRig(.quickGateway, router: away) { rig in
            try await rig.answer(up: false)
            rig.routers = [Rig.home]
            try await rig.answer(up: true) // began away
            rig.routers = [away]
            try await rig.answer(up: false)
            try await rig.answer(up: false)
            #expect(rig.posted().isEmpty, "it never answered there")

            let behind: Set = ["203.0.113.1"]
            rig.routers = behind
            try await rig.answer(up: false)
            try await rig.answer(up: true)
            rig.routers = [away]
            try await rig.answer(up: false)
            rig.routers = behind
            try await rig.answer(up: false) // began where it never answered
            #expect(rig.posted().isEmpty)
            try await rig.answer(up: false)
            #expect(rig.posted() == down)
        }
    }

    /// A failure ends a slow spell. Where failures don't count, the first answer after them does. That goes for every rule, also
    /// for one that names the home network while another one is shown, and if a check at home fails first.
    @Test(arguments: [(true, true), (false, true), (false, false)]) func aSlowSpellEndsWithATrip(stillAway: Bool, up: Bool) async throws {
        try await withRig(.quickGateway) { rig in
            let slow = AlertRuleTrigger.latencyAbove(milliseconds: 100), home = AlertRuleConditions(networkID: rig.networkID)
            rig.rules.add(AlertRule(name: "Slow for long", trigger: slow, minimumDuration: 0.5))
            rig.rules.add(AlertRule(name: "Slow at home", trigger: slow, conditions: home, minimumDuration: 0.5))
            try await rig.answer(up: true, latency: 600)
            #expect(rig.posted() == ["High Latency Detected"])

            try rig.joinAnotherNetwork(router: away)
            try await rig.answer(up: false)
            try await Task.sleep(for: .seconds(0.5))
            rig.routers = [stillAway ? away : Rig.home]
            try await rig.answer(up: false) // began at the other network
            try await rig.answer(up: up, latency: 600)
            #expect(rig.posted() == (up ? ["High Latency Detected"] : ["Any down", "Target Down"]), "slow again, but not for long")
            try rig.scanFindsTheDevice(at: Rig.home) // the home network is shown again
            try await rig.answer(up: true, latency: 600)
            #expect(!rig.posted().contains("Slow at home"))
        }
    }

    /// Its answer at another network, where the home devices aren't shown, ends the outage for no device's rule. At home it does.
    @Test func aRuleThatMissedTheRecoveryAlertsAtTheNextOutage() async throws {
        try await withRig(.quickGateway) { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            #expect(rig.posted() == down)
            try rig.joinAnotherNetwork(router: away)
            try await rig.answer(up: true)
            #expect(rig.posted() == ["Any back", "Target Recovered"])
            try rig.joinAnotherNetwork(router: "203.0.113.1")
            try await rig.answer(up: false)

            rig.routers = [Rig.home]
            try rig.scanFindsTheDevice(at: Rig.home)
            try await rig.answer(up: true)
            #expect(rig.posted() == ["Any back", "NAS back"])
            try await rig.answer(up: false)
            #expect(rig.posted() == down)
        }
    }

    /// A router that loses power takes its own network with it. A Mac that was on two networks hasn't moved.
    @Test func aDeadRouterIsDownWhenTheMacWasOnASecondNetworkToo() async throws {
        try await withRig(.quickGateway) { rig in
            rig.routers = [Rig.home, away]
            try await rig.answer(up: true)
            try await rig.answer(up: true)
            rig.routers = [away]
            try await rig.answer(up: false)
            #expect(rig.posted() == down)

            rig.routers = [Rig.home]
            try await rig.answer(up: true)
            try await rig.answer(up: true)
            #expect(rig.posted() == back)
            rig.routers = [away]
            try await rig.answer(up: false)
            #expect(rig.posted().isEmpty, "it never answered through the second network alone")
        }
    }

    /// A device the user named "Gateway" and one that a rule linked are no network's router, and a dead router can take the
    /// Mac's route with it.
    @Test func theseCanBeDownAnywhere() async throws {
        let cases: [(Rig.Kind, Set<String>)] = [(.namedGateway, [away]), (.linkedGateway, [away]), (.gateway, [])]
        for (kind, routers) in cases {
            try await withRig(kind, router: routers.first ?? Rig.home) { rig in
                rig.routers = routers
                try await rig.step(up: false)
                #expect(rig.posted() == down, "\(kind)")
            }
        }
    }

    /// The app adds all its targets at once. The user can name a device "Gateway" and add it, but only by itself.
    @Test func onlyTheTargetOfTheFirstLaunchIsMeant() throws {
        let first = try #require(DefaultTargetsProvider.defaultTargets.first)
        let container = try Rig.container()
        func isMeant(addedAfter wait: TimeInterval = 0, _ change: (NetworkTarget) -> Void = { _ in }) throws -> Bool {
            let context = ModelContext(container)
            let target = NetworkTarget(name: first.name, host: Rig.home, targetProtocol: first.protocol, checkInterval: first.interval, timeout: 3)
            change(target)
            context.insert(target)
            context.insert(NetworkTarget(name: "Example DNS", host: "192.0.2.53", targetProtocol: .icmp, createdAt: target.createdAt - wait))
            return DefaultTargetsProvider.isStartingGateway(target)
        }
        #expect(try isMeant())
        #expect(try !isMeant(addedAfter: 5))
        #expect(try !isMeant { $0.name = "gateway" })
        #expect(try !isMeant { $0.targetProtocol = .tcp })
        #expect(try !isMeant { $0.port = 80 })
        #expect(try !isMeant { $0.checkInterval = 5 })
        #expect(try !isMeant { $0.timeout = 5 })
    }

    @Test func onlyTheRoutersOfItsOwnNetworksCount() {
        let live = NetworkUtilities.IPv4Network(
            networkAddress: 0xC000_0200, broadcastAddress: 0xC000_02FF, interfaceAddress: 0xC000_020A, netmask: 0xFFFF_FF00
        )
        func routers(_ routes: [String: String]) -> Set<String> {
            DefaultTargetsProvider.currentRouters(routerOf: { routes[$0] }, networks: (routes.keys + ["en9"]).map {
                NetworkProfile(interfaceName: $0, ipAddress: "192.0.2.10", network: live, connectionType: .ethernet)
            })
        }
        for name in ["en0", "bridge0", "vlan0", "bond0"] {
            #expect(routers([name: away]) == [away])
        }
        #expect(routers(["en0": away, "en7": Rig.home]) == [away, Rig.home], "Ethernet beside Wi-Fi")
        #expect(routers(["en0": Rig.home, "utun4": away]) == [Rig.home], "a VPN's")
        #expect(routers([:]).isEmpty)
    }
}

// MARK: - Rig

/// Runs `body` on a fresh rig and closes it, also when the body throws.
@MainActor
private func withRig(
    _ kind: Rig.Kind = .nas, router: String = Rig.home, _ body: @MainActor (Rig) async throws -> Void
) async throws {
    let rig = try Rig(kind, router: router)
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
    /// The device's own target, the "Gateway" of the first launch (also with short turns), that one linked to the device by
    /// a rule, or a device the user named "Gateway".
    enum Kind { case nas, gateway, quickGateway, linkedGateway, namedGateway }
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
    private let suite = "MonitoringMovedWhileDownTests.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let container: ModelContainer
    let networkID: UUID?
    private let start = Date(timeIntervalSinceNow: -3600)
    private var scans = 0

    init(_ kind: Kind, router: String) throws {
        routers = [router]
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
        let device = try #require(coordinator.discoveredDevices.first).id
        rules.add(AlertRule(name: "Any down", trigger: .wentOffline))
        rules.add(AlertRule(name: "Any back", trigger: .cameOnline))
        rules.add(AlertRule(name: "NAS down", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device)))
        rules.add(AlertRule(name: "NAS back", trigger: .cameOnline, conditions: AlertRuleConditions(deviceID: device)))
        target = kind == .nas
            ? NetworkTarget(name: "NAS", host: "192.0.2.40", targetProtocol: .icmp, checkInterval: 0.05)
            : NetworkTarget(name: "Gateway", host: Self.home, targetProtocol: .icmp, checkInterval: kind == .quickGateway ? 0.05 : 30, timeout: 3)
        container.mainContext.insert(target)
        // The first launch adds "Gateway" with others. This one isn't checked.
        let other = NetworkTarget(name: "Example DNS", host: "192.0.2.53", targetProtocol: .icmp, isEnabled: false)
        other.createdAt = target.createdAt - (kind == .namedGateway ? 5 : 0)
        container.mainContext.insert(other)
        try container.mainContext.save()
        if [.nas, .linkedGateway].contains(kind) {
            rules.link(target: target.id, to: device)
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
        let deadline = ContinuousClock.now + .seconds(20)
        while asked == before, session.latestResults[target.id] === last {
            try #require(ContinuousClock.now < deadline, "the check didn't end")
            try await Task.sleep(for: .milliseconds(10))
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
private final class CurrentRig {
    weak var rig: Rig?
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
