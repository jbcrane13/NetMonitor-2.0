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

            try rig.scanFindsTheDevice(at: "192.0.2.50")
            try await rig.answer(up: false) // the old address: not recorded, the target follows its device
            #expect(rig.target.host == "192.0.2.50")
            try await rig.answer(up: true)
            #expect(rig.posted() == back, "back at the new address")

            try await rig.answer(up: false)
            #expect(rig.posted() == down, "the next outage")
        }
    }

    @Test func aNewAddressThatFailsFirstIsStillTheSameOutage() async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            #expect(rig.posted() == down)

            try rig.scanFindsTheDevice(at: "192.0.2.50")
            try await rig.answer(up: false)
            try await rig.answer(up: false)
            #expect(rig.target.host == "192.0.2.50")
            #expect(rig.posted().isEmpty, "the new address failing is no second outage")

            try await rig.answer(up: true)
            #expect(rig.posted() == back)
        }
    }

    /// Monitoring stopped before the first check at the new address, then started on another network with
    /// the same subnet: another host has the address there, or none does. It isn't the device's outage.
    @Test(arguments: [true, false])
    func aStopForgetsTheOutageTheTargetMovedWith(up: Bool) async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            try rig.scanFindsTheDevice(at: "192.0.2.50")
            try await rig.answer(up: false) // the target follows its device
            #expect(rig.target.host == "192.0.2.50")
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
            try rig.scanFindsTheDevice(at: "192.0.2.50")
            try await rig.answer(up: false) // the target follows its device
            #expect(rig.target.host == "192.0.2.50")
            #expect(rig.posted() == down)

            try rig.joinAnotherNetwork()
            try await rig.answer(up: up)
            #expect(rig.posted() == (up ? [] : ["Any down", "Target Down"]))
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

    @Test func aRuleForTheNewAddressHearsOfTheRecoveryOnce() async throws {
        try await withRig { rig in
            rig.addRecoveryRule(named: "B back", address: "192.0.2.50")
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            #expect(rig.posted() == down)

            try rig.scanWithoutTheDeviceUntilItIsOffline()
            _ = rig.posted()
            try rig.scanFindsItBack(at: "192.0.2.50")
            #expect(rig.posted().filter { $0 == "B back" } == ["B back"], "the scan reports it")

            try await rig.answer(up: true) // the old address: not recorded, the target follows its device
            #expect(rig.target.host == "192.0.2.50")
            try await rig.answer(up: true)
            let fromTheTarget = rig.posted()
            #expect(!fromTheTarget.contains("B back"), "posted by the target: \(fromTheTarget)")
        }
    }

    /// The same for a rule that wasn't there for the failed checks, also at the old address.
    @Test(arguments: ["192.0.2.40", "192.0.2.50"])
    func aRuleAddedDuringTheOutageHearsOfTheRecoveryOnce(address: String) async throws {
        try await withRig { rig in
            try await rig.answer(up: true)
            try await rig.answer(up: false)
            #expect(rig.posted() == down)

            try rig.scanWithoutTheDeviceUntilItIsOffline()
            _ = rig.posted()
            rig.addRecoveryRule(named: "Added back", address: address)
            try rig.scanFindsItBack(at: address)
            #expect(rig.posted() == ["Added back"], "the scan reports it")

            if address != rig.target.host {
                try await rig.answer(up: true) // the old address: not recorded, the target follows its device
            }
            try await rig.answer(up: true)
            #expect(rig.posted() == back, "the rest hear of it from the target")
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

/// One saved device with a monitored target and rules naming it, monitoring under way.
@MainActor
private final class Rig {
    let target: NetworkTarget
    private let session: MonitoringSession
    private let coordinator: DeviceDiscoveryCoordinator
    private let alerts: MacAlertDispatcher
    private let poster = Poster()
    private let checks = HeldChecks()
    private let pathChanges = JoinGeneration()
    private let suite = "MonitoringMovedWhileDownTests.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let container: ModelContainer
    private let networkID: UUID?
    private let start = Date(timeIntervalSinceNow: -3600)
    private var scans = 0

    init() throws {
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
        manager.detectLocalNetwork()
        networkID = manager.localProfile?.id
        coordinator = DeviceDiscoveryCoordinator(
            modelContext: container.mainContext, bonjourScanner: BonjourDiscoveryService(), networkProfileManager: manager,
            scanHistory: .forTesting(), dispatcher: DeviceEventDispatcher(), joinClock: .forTests
        )
        session = MonitoringSession(
            modelContext: container.mainContext, anyHTTPService: checks, anyICMPService: checks, anyTCPService: checks, defaults: defaults
        )
        session.pathChanges = pathChanges
        let rules = AlertRuleStore(defaults: defaults)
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

    func addRecoveryRule(named name: String, address: String) {
        AlertRuleStore(defaults: defaults).add(AlertRule(name: name, trigger: .cameOnline, conditions: AlertRuleConditions(device: address)))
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
        pathChanges.advance()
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
