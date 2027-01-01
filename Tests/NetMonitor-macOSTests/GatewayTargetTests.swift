import Foundation
import SwiftData
import Testing
import UserNotifications
import NetMonitorCore
import NetworkScanKit
@testable import NetMonitor_macOS

@Suite("The app's starting Gateway target (#1141)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct GatewayTargetSeedTests {
    @Test func aGatewayAddedAloneStaysQuietAway() async throws {
        let container = try TargetRig.makeContainer()
        let context = container.mainContext
        let defaults = InMemoryDefaults()
        let home = "192.0.2.1"
        context.insert(NetworkTarget(name: "Example DNS", host: "192.0.2.53", targetProtocol: .icmp, isEnabled: false))
        try context.save()
        defaults.set(true, forKey: DefaultTargetsProvider.gatewayWaitsKey)
        try DefaultTargetsProvider.addMissing(to: context, gatewayOnly: true, defaults: defaults) { home }
        let saved = try context.fetch(FetchDescriptor<NetworkTarget>())
        #expect(saved.count == 2)
        let gateway = try #require(saved.first { $0.name == "Gateway" })
        #expect(gateway.host == home)

        let failedChecks = TargetChecks()
        let session = MonitoringSession(
            modelContext: context, anyHTTPService: failedChecks, anyICMPService: failedChecks, anyTCPService: failedChecks,
            defaults: defaults
        )
        let poster = TargetPoster()
        var routerReads = 0
        let alerts = MacAlertDispatcher(
            service: NotificationService(poster: poster, defaults: defaults), store: AlertRuleStore(defaults: defaults),
            defaults: defaults, currentRouters: {
                routerReads += 1
                return ["198.51.100.1"]
            }
        )
        alerts.attach(to: session, discovery: nil)
        session.startMonitoring()
        defer { session.stopMonitoring() }
        try await failedChecks.waitForCheck()
        await failedChecks.answer(up: false)
        try await HostedWindow.waitUntil("Gateway's check finished") {
            routerReads >= 2 || session.latestResults[gateway.id] != nil
        }
        #expect(poster.requests.isEmpty)
        #expect(session.latestResults[gateway.id] == nil)
        #expect(!session.hasTargetDown)
        #expect(try context.fetchCount(FetchDescriptor<TargetMeasurement>()) == 0)
        await session.stopMonitoringAndWait()

        // Clear All Data empties the store and calls addMissing again.
        let oldID = gateway.id
        for target in saved { context.delete(target) }
        try context.save()
        try DefaultTargetsProvider.addMissing(to: context, defaults: defaults) { home }
        let replacement = try context.fetch(FetchDescriptor<NetworkTarget>())
        let newGateway = try #require(replacement.first { $0.name == "Gateway" })
        #expect(newGateway.id != oldID)
        // Isolate the saved provenance from the legacy same-second heuristic.
        for target in replacement where target != newGateway { context.delete(target) }
        try context.save()
        #expect(DefaultTargetsProvider.isStartingGateway(newGateway, defaults: defaults))

        let manual = NetworkTarget(
            name: "Gateway", host: "192.0.2.77", targetProtocol: .icmp, checkInterval: 30, timeout: 3, createdAt: newGateway.createdAt
        )
        let manualID = manual.id
        try TargetAdder.add(manual, to: context, session: nil)
        let manualGateway = try #require(context.fetch(FetchDescriptor<NetworkTarget>()).first { $0.id == manualID })
        #expect(!DefaultTargetsProvider.isStartingGateway(manualGateway, defaults: defaults))
    }
}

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
                #expect(!rig.session.hasTargetDown, "no warning in the menu bar")
                #expect(rig.session.latestResults.isEmpty, "Gateway is absent from the list")
            }

            rig.routers = [TargetRig.home]
            try rig.scanFindsTheDevice(at: TargetRig.home)
            try await rig.answer(up: false)
            #expect(rig.posted().isEmpty, "a check that began at the other network")
            try await rig.answer(up: true)
            #expect(rig.posted().isEmpty, "nothing was down")
            try await rig.answer(up: false)
            #expect(rig.posted() == down, "a real outage at home")
        }
    }

    @Test func itIsNotDownWhenMonitoringStartsAtAnotherNetwork() async throws {
        try await withRig(.gateway, routers: [away]) { rig in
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

                rig.routers = [TargetRig.home]
                try rig.scanFindsTheDevice(at: TargetRig.home)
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
            rig.routers = [TargetRig.home]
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

            rig.routers = [TargetRig.home]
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

            rig.routers = [TargetRig.home]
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
        try await withRig(.quickGateway, routers: [away]) { rig in
            try await rig.answer(up: false)
            rig.routers = [TargetRig.home]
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
            rig.routers = [stillAway ? away : TargetRig.home]
            try await rig.answer(up: false) // began at the other network
            try await rig.answer(up: up, latency: 600)
            #expect(rig.posted() == (up ? ["High Latency Detected"] : ["Any down", "Target Down"]), "slow again, but not for long")
            try rig.scanFindsTheDevice(at: TargetRig.home) // the home network is shown again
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

            rig.routers = [TargetRig.home]
            try rig.scanFindsTheDevice(at: TargetRig.home)
            try await rig.answer(up: true)
            #expect(rig.posted() == ["Any back", "NAS back"])
            try await rig.answer(up: false)
            #expect(rig.posted() == down)
        }
    }

    /// A router that loses power takes its own network with it. A Mac that was on two networks hasn't moved.
    @Test func aDeadRouterIsDownWhenTheMacWasOnASecondNetworkToo() async throws {
        try await withRig(.quickGateway) { rig in
            rig.routers = [TargetRig.home, away]
            try await rig.answer(up: true)
            try await rig.answer(up: true)
            rig.routers = [away]
            try await rig.answer(up: false)
            #expect(rig.posted() == down)

            rig.routers = [TargetRig.home]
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
        let cases: [(TargetRig.Kind, Set<String>)] = [(.namedGateway, [away]), (.linkedGateway, [away]), (.gateway, [])]
        for (kind, routers) in cases {
            try await withRig(kind, routers: routers) { rig in
                try await rig.step(up: false)
                #expect(rig.posted() == down, "\(kind)")
            }
        }
    }

    /// The app adds all its targets at once. The user can name a device "Gateway" and add it, but only by itself.
    @Test func onlyTheTargetOfTheFirstLaunchIsMeant() throws {
        let first = try #require(DefaultTargetsProvider.defaultTargets.first)
        let container = try TargetRig.makeContainer()
        func isMeant(addedAfter wait: TimeInterval = 0, _ change: (NetworkTarget) -> Void = { _ in }) throws -> Bool {
            let context = ModelContext(container)
            let target = NetworkTarget(
                name: first.name, host: TargetRig.home, targetProtocol: first.protocol, checkInterval: first.interval, timeout: 3
            )
            change(target)
            context.insert(target)
            context.insert(NetworkTarget(name: "Example DNS", host: "192.0.2.53", targetProtocol: .icmp, createdAt: target.createdAt - wait))
            return DefaultTargetsProvider.isStartingGateway(target, defaults: InMemoryDefaults())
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
        #expect(routers(["en0": away, "en7": TargetRig.home]) == [away, TargetRig.home], "Ethernet beside Wi-Fi")
        #expect(routers(["en0": TargetRig.home, "utun4": away]) == [TargetRig.home], "a VPN's")
        #expect(routers([:]).isEmpty)
    }

    @Test func theHomeRouterDiesDuringTheFirstCheckOnTwoNetworks() async throws {
        try await withRig(.quickGateway, routers: [TargetRig.home, away]) { rig in
            rig.rules.add(AlertRule(name: "Down long", trigger: .wentOffline, minimumDuration: 1e-9))
            try await rig.waitForCheck()
            rig.routers = [away]
            try await rig.answer(up: false)
            let first = rig.posted()
            try await rig.answer(up: false)
            try await HostedWindow.waitUntil("The home Gateway is shown offline") {
                rig.session.latestResults[rig.target.id]?.isReachable == false
            }
            #expect(first == down)
            #expect(rig.posted() == ["Down long"])
        }
    }

    @Test(arguments: [false, true])
    func aScanEndsTheOutageBeforeTheFirstCheckBackHome(answers: Bool) async throws {
        try await withRig(.quickGateway) { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            #expect(rig.posted() == down)
            try rig.scanWithoutTheDeviceUntilItIsOffline()
            try await rig.answer(up: false)
            _ = rig.posted()

            try rig.joinAnotherNetwork(router: away)
            try await rig.answer(up: false)
            try await rig.answer(up: false)
            #expect(rig.posted().isEmpty)
            rig.routers = [TargetRig.home]
            rig.networkChanges()
            try await rig.answer(up: false) // This check began away.
            try rig.scanFindsItBack(at: TargetRig.home)
            let scanAlerts = rig.posted()
            try await rig.answer(up: answers)
            try await HostedWindow.waitUntil("The home Gateway shows its first result since returning") {
                rig.session.latestResults[rig.target.id]?.isReachable == answers
            }
            #expect(scanAlerts == ["Any back", "NAS back"])
            #expect(rig.posted() == (answers ? back : ["Any down", "NAS down"]))
        }
    }

    @Test func aDurationRuleKeepsTimingTheHomeOutageWhileAway() async throws {
        try await withRig(.quickGateway) { rig in
            let device = try #require(rig.coordinator.discoveredDevices.first)
            rig.rules.add(AlertRule(
                name: "NAS down 1 s", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device.id), minimumDuration: 1
            ))
            try await rig.answer(up: false)
            #expect(rig.posted() == down)
            try rig.joinAnotherNetwork(router: away)
            try await rig.answer(up: false)
            try await Task.sleep(for: .seconds(1))
            rig.routers = [TargetRig.home]
            rig.networkChanges()
            try rig.scanFindsTheDevice(at: TargetRig.home)
            try await rig.answer(up: false) // This check began away.
            #expect(rig.posted().isEmpty)
            try await rig.answer(up: false)
            try await HostedWindow.waitUntil("The home Gateway is shown offline") {
                rig.session.latestResults[rig.target.id]?.isReachable == false
            }
            #expect(rig.posted() == ["NAS down 1 s"])
        }
    }

    @Test(arguments: [(true, true), (false, true), (true, false)])
    func thePreviousBackupReturnsOrTheMacLeavesDuringTheCheck(answeredOnBoth: Bool, backupReturns: Bool) async throws {
        try await withRig(.quickGateway, routers: [TargetRig.home, away]) { rig in
            if answeredOnBoth { try await rig.answer(up: true) } else { try await rig.waitForCheck() }
            rig.routers = [TargetRig.home]
            try await rig.answer(up: true) // The backup dropped during this check.
            if backupReturns { rig.routers = [away] } else { try rig.joinAnotherNetwork(router: "203.0.113.1") }

            try await rig.answer(up: false)
            #expect(rig.posted() == (backupReturns ? down : []))
            #expect(rig.session.hasTargetDown == backupReturns)
            try await rig.answer(up: false)
            #expect(rig.session.hasTargetDown == backupReturns)
            #expect(rig.posted().isEmpty)
        }
    }
}
