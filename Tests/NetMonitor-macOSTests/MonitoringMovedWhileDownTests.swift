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
            #expect(rig.session.recentLatencies.isEmpty, "the graph was the old address's (#1183)")
            try await rig.answer(up: true)

            #expect(rig.posted().isEmpty)
        }
    }
}

/// Readings are shown only on the connection they were taken on (#1183). `answer` answers the check under way, which
/// started before whatever the test did last.
@Suite("Monitoring readings after a network change (#1183)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct MonitoringReadingsPerJoinTests {
    @Test func aJoinStartsAgainAndALateAnswerIsOnlySaved() async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: true)
            #expect(rig.shown == 2)
            try rig.joinAnotherNetwork()
            #expect(rig.shown == nil)
            #expect(rig.session.onlineTargetCount == 0)
            #expect(rig.session.averageLatencyString == "—")

            try await rig.answer(up: true)
            #expect(rig.shown == nil, "that check started on the network before")
            #expect(try rig.container.mainContext.fetchCount(FetchDescriptor<TargetMeasurement>()) == 3)

            try await rig.answer(up: true)
            #expect(rig.shown == 1)
        }
    }

    @Test(arguments: [true, false])
    func anOutageStillEndsAcrossAChange(isJoin: Bool) async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            #expect(rig.posted() == ["Any down", "NAS down", "Target Down"])

            if isJoin { rig.networkChanges() } else { try rig.anotherRouterIsNoticed() }
            #expect(rig.shown == nil)
            try await rig.answer(up: true)
            #expect(rig.posted() == ["Any back", "NAS back", "Target Recovered"])
        }
    }

    @Test func aTargetDownBeforeAWakeStaysDownForTheIcon() async throws {
        try await withRig { rig in
            try await rig.answer(up: false)
            _ = rig.posted()
            rig.networkChanges()
            #expect(rig.shown == nil)
            #expect(rig.session.hasTargetDown)

            try await rig.answer(up: false)
            try await rig.answer(up: false)
            #expect(rig.session.offlineTargetCount == 1)
            #expect(rig.posted().isEmpty, "the same outage")

            try await rig.answer(up: true)
            #expect(!rig.session.hasTargetDown)
        }
    }

    @Test func aPathReportedAgainKeepsTheGraph() async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            rig.pathIsReportedAgain()
            #expect(rig.shown == 1)
            try await rig.answer(up: true)
            rig.appDetectsTheNetwork()
            try await rig.answer(up: true)
            #expect(rig.shown == 3)
        }
    }

    /// While the network is in question, only readings taken since are shown, in a graph of their own.
    @Test func aHoldStartsAgainAndSoDoesItsEnd() async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: true)

            try rig.anotherRouterIsNoticed()
            #expect(rig.shown == nil)
            try await rig.answer(up: true)
            #expect(rig.shown == nil, "that check started before the hold")
            try await rig.answer(up: true)
            #expect(rig.shown == 1)

            rig.appDetectsTheNetwork()
            try await rig.answer(up: true)
            #expect(rig.shown == 2, "that check started during the hold")
            try await rig.answer(up: true)
            #expect(rig.shown == 1)
        }
    }

    /// The second hold can be about another router than the first, so it gets a graph of its own.
    @Test func aSecondHoldStartsAgainWithNoCheckBetween() async throws {
        try await withRig { rig in
            try await rig.answer(up: true) // the next check is already under way
            try rig.anotherRouterIsNoticed()
            try await rig.answer(up: true)
            try await rig.answer(up: true)
            #expect(rig.shown == 1, "the first hold's")

            rig.appDetectsTheNetwork()
            #expect(rig.shown == 1)
            try rig.anotherRouterIsNoticed()
            #expect(rig.shown == nil)
            try await rig.answer(up: true)
            #expect(rig.shown == nil, "that check started in the first hold")
            try await rig.answer(up: true)
            #expect(rig.shown == 1)
        }
    }

    @Test func anOpenPageIsToldOfAJoinAndOfALateAnswer() async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            rig.networkChanges()
            #expect(await rig.openPageIsTold { rig.appDetectsTheNetwork() }, "no check has finished")
            #expect(try await rig.openPageIsTold { try await rig.answer(up: true) })
            #expect(rig.shown == nil)
        }
    }

    /// At launch the first check can start before the app has said where the Mac is.
    @Test func theFirstReadingAfterLaunchIsShown() async throws {
        try await withRig { rig in
            let source = rig.session.joinedAt
            rig.session.joinedAt = nil
            try await rig.waitForCheck()
            rig.session.joinedAt = source

            try await rig.answer(up: true)
            #expect(rig.shown == 1)
        }
    }

    /// The network page's Latency card and the menu bar, open through a join.
    @Test func theCardAndTheMenuBarStartAgain() async throws {
        try await withRig { rig in
            HostedPageStores.keep(rig.container) // The windows close before the rig does; a late redraw still reads its rows.
            let card = HostedWindow(), menu = HostedWindow()
            card.window.setContentSize(NSSize(width: 580, height: 210))
            menu.window.setContentSize(NSSize(width: 360, height: 540))
            HostedWindow.readTextAsAccessibility(true)
            defer {
                card.close()
                menu.close()
                HostedWindow.readTextAsAccessibility(false)
            }
            @MainActor func show(_ inCard: String, _ inMenu: String, _ step: String) async throws {
                try await HostedWindow.waitUntil("\(step): \(inCard), \(inMenu)") { card.texts.contains(inCard) && menu.texts.contains(inMenu) }
                for (name, window) in [("card", card), ("menu", menu)] {
                    let view = try #require(window.window.contentView?.superview)
                    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    try Attachment.record(Array(#require(bitmap.representation(using: .png, properties: [:]))), named: "1183-\(step)-\(name).png")
                }
            }
            card.show(GeometryReader { _ in NetworkDetailView.gatewayCard(session: rig.session, findRouter: { "192.0.2.40" }) })
            menu.show(MenuBarPopoverView(session: rig.session, deviceDiscovery: rig.coordinator, findRouter: { "192.0.2.40" }, onClose: {}))
            try await rig.answer(up: true)
            try await rig.answer(up: true)
            try await show("0.0ms", "NAS", "before") // The jitter, which takes two readings.

            rig.networkChanges()
            rig.appDetectsTheNetwork()
            try await show("No gateway readings", "No readings yet", "joined")

            try await rig.answer(up: true)
            try await rig.answer(up: true)
            try await show("10ms", "Collecting data…", "next") // One reading, so no graph.

            try await rig.answer(up: true)
            await rig.stop()
            try await show("0.0ms", "Stopped", "stopped")
            try #require(menu.texts.contains("NAS") && rig.shown == 2)
            let generation = rig.coordinator.joinClock.generation.value
            rig.paths.yield("satisfied|wifi-en0")
            try await show("0.0ms", "NAS", "same-path")
            try #require(try await rig.openPageIsTold {
                rig.paths.yield("unsatisfied")
                try await HostedWindow.waitUntil("The clock received the disconnect") {
                    rig.coordinator.joinClock.generation.value > generation
                }
            }, "An open page is told of the disconnect")
            try await show("No gateway readings", "No gateway readings", "disconnected")
            #expect(menu.texts.contains("No readings yet"))
            #expect(rig.coordinator.joinClock.generation.value == generation + 1)

            rig.target.isEnabled = false
            rig.networkChanges()
            rig.appDetectsTheNetwork()
            try await show("No gateway readings", "No targets configured", "none")
        }
    }
}

// MARK: - Rig

/// Runs `body` on a fresh rig and closes it, also when the body throws.
@MainActor
private func withRig(_ body: @MainActor (Rig) async throws -> Void) async throws {
    let rig = try Rig()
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
    let target: NetworkTarget
    let rules: AlertRuleStore
    private let router = Router()
    private let identity: NetworkIdentityController
    let session: MonitoringSession
    let coordinator: DeviceDiscoveryCoordinator
    private let alerts: MacAlertDispatcher
    private let poster = Poster()
    private let checks = HeldChecks()
    private let join: NetworkJoinClock
    let paths: AsyncStream<String>.Continuation
    private let folder: URL
    private let suite = "MonitoringMovedWhileDownTests.\(UUID().uuidString)"
    private let defaults: UserDefaults
    let container: ModelContainer
    private let networkID: UUID?
    private let start = Date(timeIntervalSinceNow: -3600)
    private var scans = 0

    init() throws {
        let (pathKeys, paths) = AsyncStream<String>.makeStream()
        self.paths = paths
        join = NetworkJoinClock(changes: pathKeys)
        join.networkIsCurrent = { _ in true }
        paths.yield("satisfied|wifi-en0")
        defaults = try #require(UserDefaults(suiteName: suite))
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self, LocalDevice.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(
            UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none
        ))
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
        alerts = MacAlertDispatcher(service: NotificationService(poster: poster, defaults: defaults), store: rules, defaults: defaults)
        alerts.attach(to: session, discovery: coordinator)

        #expect(coordinator.reconcileScan([Self.nas(at: "192.0.2.40")], profileID: networkID, now: start))
        let device = try #require(coordinator.discoveredDevices.first).id
        rules.add(AlertRule(name: "Any down", trigger: .wentOffline))
        rules.add(AlertRule(name: "Any back", trigger: .cameOnline))
        rules.add(AlertRule(name: "NAS down", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device)))
        rules.add(AlertRule(name: "NAS back", trigger: .cameOnline, conditions: AlertRuleConditions(deviceID: device)))
        target = NetworkTarget(name: "NAS", host: "192.0.2.40", targetProtocol: .icmp, checkInterval: 0.05)
        container.mainContext.insert(target)
        try container.mainContext.save()
        rules.link(target: target.id, to: device)
        session.startMonitoring()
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
    func answer(up: Bool) async throws {
        try await waitForCheck()
        await checks.answer(up: up)
        try await waitForCheck()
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

/// Holds each check until the test answers it.
private actor HeldChecks: NetMonitor_macOS.NetworkMonitorService {
    private var waiting: CheckedContinuation<Bool, Never>?
    private var isClosed = false

    var isHolding: Bool {
        waiting != nil
    }

    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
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
