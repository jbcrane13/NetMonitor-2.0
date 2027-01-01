import Foundation
import NetMonitorCore
import SwiftData
import SwiftUI
import Testing
@preconcurrency import UserNotifications
@testable import NetMonitor_macOS

@MainActor
private final class ReviewPoster: NotificationRequestPosting {
    private(set) var requests: [UNNotificationRequest] = []
    func post(_ request: UNNotificationRequest) { requests.append(request) }
}

@Suite("Confirming a rule when its target cannot be saved (#1230)", .serialized)
@MainActor
struct PlainRuleSaveFailurePageTests {
    enum Fault: String, CaseIterable {
        case writes, readsAndWrites

        var statements: (fail: String, recover: String) {
            switch self {
            case .writes: (
                "CREATE TRIGGER failed_target_write BEFORE INSERT ON ZNETWORKTARGET BEGIN SELECT 1 FROM missing; END",
                "DROP TRIGGER failed_target_write"
            )
            case .readsAndWrites: ("ALTER TABLE ZNETWORKTARGET RENAME TO ZHIDDEN_TARGETS", "ALTER TABLE ZHIDDEN_TARGETS RENAME TO ZNETWORKTARGET")
            }
        }
    }

    @Test(.timeLimit(.minutes(2)), arguments: Fault.allCases)
    func failedConfirmKeepsTheDraftAndTheRetryChecksOneLinkedTarget(_ fault: Fault) async throws {
        let suite = "nm-rule-confirm-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = FileManager.default.temporaryDirectory.appending(path: "\(suite).store")
        let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
        try #require(!outcome.isDegraded)
        let container = outcome.store, context = container.mainContext
        HostedPageStores.keep(container)
        let device = LocalDevice(ipAddress: "192.0.2.40", macAddress: "02:00:00:00:00:40", hostname: "NAS", deviceType: .storage)
        context.insert(device)
        try context.save()
        try #require(RuleDevice.candidates(network: nil, in: context).map(\.id) == [device.id])
        let model = PlainRuleMacViewModel(parser: FixedRuleIntentParser.uiTest, timing: RuleTiming(targetCheckInterval: 30))
        let store = AlertRuleStore(defaults: defaults), stub = RuleTargetCheck()
        let session = MonitoringSession(modelContext: context, anyHTTPService: stub, anyICMPService: stub, anyTCPService: stub, defaults: defaults)
        let page = HostedWindow()
        page.window.setContentSize(NSSize(width: 650, height: 460))
        HostedWindow.readTextAsAccessibility(true)
        defer {
            session.stopMonitoring()
            page.close()
            HostedWindow.readTextAsAccessibility(false)
        }
        page.show(Form {
            PlainRuleSection(viewModel: model, networkID: nil, targets: [], isScanning: false, isMonitoring: false) {
                model.confirm(store: store, context: context, session: session, startMonitoring: model.startsMonitoring && model.usesTarget)
            }
        }.modelContainer(container).environment(store))

        let errorText = "That couldn't be saved. Try again."
        func showsError() -> Bool { page.text("rules_draft_saveError") == errorText || page.texts.contains(errorText) }
        func draft() async throws {
            let previous = model.draft?.rule.id
            model.text = "Tell me if the NAS is down for more than five minutes"
            try await press("rules_button_parse", on: page)
            try await HostedWindow.waitUntil("A fresh draft is shown") {
                model.draft.map { $0.rule.id != previous && $0.offersTarget } == true
            }
        }
        func confirmFails() async throws {
            try await press("rules_button_confirm", on: page)
            try await HostedWindow.waitUntil("The target save error is visible", showsError)
            #expect(model.draft != nil && !session.isMonitoring)
            #expect(AlertRuleStore(defaults: defaults).rules.isEmpty)
        }

        try await draft()
        try sql(fault.statements.fail, at: url)
        var faultActive = true
        defer { if faultActive { try? sql(fault.statements.recover, at: url) } }
        try await confirmFails()
        let view = try #require(page.window.contentView?.superview)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try Attachment.record(Array(#require(bitmap.representation(using: .png, properties: [:]))), named: "1230-\(fault.rawValue).png")
        if fault == .writes {
            try await draft()
            #expect(!showsError())
            try await confirmFails()
            try await press("rules_draft_cancel", on: page)
            try await HostedWindow.waitUntil("Cancel clears the draft and error") { model.draft == nil && !showsError() }
            try await draft()
            try await confirmFails()
        }

        try sql(fault.statements.recover, at: url)
        faultActive = false
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<NetworkTarget>()) == 0)
        try await press("rules_button_confirm", on: page)
        try await HostedWindow.waitUntil("The draft closed and a target was checked") { model.draft == nil && !session.latestResults.isEmpty }
        let saved = try ModelContext(container).fetch(FetchDescriptor<NetworkTarget>())
        try #require(saved.count == 1)
        #expect(AlertRuleStore(defaults: defaults).rules.count == 1)
        #expect(store.device(forTarget: saved[0].id) == device.id)
        #expect(session.latestResults[saved[0].id]?.isReachable == true)
        await session.stopMonitoringAndWait()
    }

    private func press(_ id: String, on page: HostedWindow) async throws {
        try await HostedWindow.waitUntil("The button \(id) is enabled") {
            page.element(id)?.value(forKey: "accessibilityEnabled") as? Bool == true
        }
        let button = try #require(page.element(id))
        let selector = NSSelectorFromString("accessibilityPerformPress")
        let action = try #require(button.method(for: selector))
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        _ = unsafeBitCast(action, to: Press.self)(button, selector)
    }

    private func sql(_ statement: String, at url: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sqlite3")
        process.arguments = [url.path, statement]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
}

private actor RuleTargetCheck: NetMonitor_macOS.NetworkMonitorService {
    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        MeasurementResult(targetID: request.id, timestamp: Date(), latency: 10, isReachable: true, errorMessage: nil)
    }
}

/// The #574 review of described rules: one alert per outage, targets that come and go, links
/// that follow their device and rules (#450).
@Suite("Plain-English rules on the Mac: targets and links (#450, #574)", .serialized)
@MainActor
struct PlainRuleTargetLinkTests {
    private let nasSentence = "Tell me if the NAS is down for more than five minutes"

    /// Never the standard defaults: they hold the user's real rules.
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "PlainRuleTargetLinkTests.\(UUID().uuidString)"
        return try (#require(UserDefaults(suiteName: suite)), suite)
    }

    private func nas() -> LocalDevice {
        LocalDevice(ipAddress: "192.168.77.40", macAddress: "02:00:00:77:00:40", hostname: "uitest-nas", deviceType: .storage)
    }

    private func viewModel() -> PlainRuleMacViewModel {
        PlainRuleMacViewModel(parser: FixedRuleIntentParser.uiTest, timing: RuleTiming(targetCheckInterval: 30))
    }

    private func alerts(_ store: AlertRuleStore, _ defaults: UserDefaults, _ poster: ReviewPoster, devices: [LocalDevice],
                        active: Set<UUID>? = nil) -> MacRuleAlerts {
        // The network (none here) was just scanned, so the rows' statuses are current (#583).
        let alerts = MacRuleAlerts(
            store: store, service: NotificationService(poster: poster, defaults: defaults), defaults: defaults,
            currentDevices: { (devices, nil) }, presence: { PresenceSnapshot(lastScans: [nil: Date()], now: Date()) }
        )
        if let active {
            alerts.activeTargets = { active }
        }
        return alerts
    }

    private func check(_ alerts: MacRuleAlerts, _ target: UUID, host: String = "192.168.77.40", reachable: Bool, down: Bool = false,
                       up: Bool = false) {
        alerts.handle(targetResult: TargetCheckOutcome(
            targetID: target, name: "NAS", host: host, isReachable: reachable, latency: reachable ? 4 : nil, wentDown: down, cameUp: up
        ))
    }

    private func scanOffline(_ device: LocalDevice) -> DeviceChangeEvent {
        .wentOffline(KnownDevice(macAddress: device.macAddress, ipAddress: device.ipAddress, name: device.hostname,
                                 firstSeen: Date().addingTimeInterval(-86400), lastSeen: Date().addingTimeInterval(-900)))
    }

    /// "Tell me when the NAS goes offline" with the offered target: one notification per outage.
    @Test func aRuleWithoutADurationAlertsOnceWhenATargetAndAScanReportTheOutage() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlertRuleStore(defaults: defaults)
        let device = nas()
        store.add(AlertRule(name: "NAS offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device.id)))
        let target = UUID()
        store.link(target: target, to: device.id)
        let poster = ReviewPoster()
        let rules = alerts(store, defaults, poster, devices: [device], active: [target])

        check(rules, target, reachable: false, down: true)
        rules.handle(deviceChanges: [scanOffline(device)], devices: [device], networkID: nil)

        #expect(poster.requests.map(\.content.title) == ["NAS offline"])
    }

    /// A manual "offline 30 min" rule on storage devices; its target is deleted while monitoring runs.
    @Test func aDeletedTargetNoLongerSilencesAManualRulesScanAlert() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlertRuleStore(defaults: defaults)
        let device = nas()
        store.add(AlertRule(name: "Storage down", trigger: .wentOffline, conditions: AlertRuleConditions(deviceType: .storage),
                            minimumDuration: 600))
        let target = UUID()
        var active: Set<UUID> = [target]
        let poster = ReviewPoster()
        let rules = MacRuleAlerts(store: store, service: NotificationService(poster: poster, defaults: defaults), defaults: defaults) {
            ([device], nil)
        }
        rules.activeTargets = { active }
        check(rules, target, reachable: true)
        rules.handle(deviceChanges: [scanOffline(device)], devices: [device], networkID: nil)
        #expect(poster.requests.isEmpty, "The target covers the NAS")

        active = []
        rules.handle(deviceChanges: [scanOffline(device)], devices: [device], networkID: nil)

        #expect(poster.requests.map(\.content.title) == ["Storage down"])
    }

    @Test func aDeletedTargetsResultsAreIgnored() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlertRuleStore(defaults: defaults)
        store.add(AlertRule(name: "Down", trigger: .wentOffline))
        let poster = ReviewPoster()
        let rules = alerts(store, defaults, poster, devices: [nas()], active: [])
        check(rules, UUID(), reachable: false, down: true)
        #expect(poster.requests.isEmpty)
    }

    /// The NAS goes down; while it's down a phone takes its address and answers the target. The
    /// NAS's outage carries on and its five-minute rule (here 50 ms) still alerts.
    @Test func anOutageStillAlertsWhenAnotherDeviceTakesTheAddress() async throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlertRuleStore(defaults: defaults)
        let device = nas()
        let phone = LocalDevice(ipAddress: "192.168.77.40", macAddress: "02:00:00:77:00:99", hostname: "phone", deviceType: .phone)
        phone.status = .offline
        store.add(AlertRule(name: "NAS offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device.id),
                            minimumDuration: 0.05))
        let target = UUID()
        store.link(target: target, to: device.id)
        let poster = ReviewPoster()
        let rules = alerts(store, defaults, poster, devices: [device, phone], active: [target])

        check(rules, target, reachable: false, down: true)
        device.status = .offline
        phone.status = .online
        try await Task.sleep(for: .milliseconds(80))
        check(rules, target, reachable: true, up: true)

        #expect(poster.requests.map(\.content.title) == ["NAS offline"])
        #expect(poster.requests.first?.content.body == "uitest-nas went offline")
    }

    @Test func deletingTheLastRuleOnADeviceRemovesItsTargetLink() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlertRuleStore(defaults: defaults)
        let container = try DeviceGroupReaderTests().makeContainer()
        let context = container.mainContext
        let row = nas()
        let target = NetworkTarget(name: "NAS", host: row.ipAddress, targetProtocol: .icmp)
        context.insert(row)
        context.insert(target)
        try context.save()
        let device = row.id
        let first = AlertRule(name: "Down", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device))
        let second = AlertRule(name: "Up", trigger: .cameOnline, conditions: AlertRuleConditions(deviceID: device))
        store.add(first)
        store.add(second)
        store.link(target: target.id, to: device)

        store.delete(id: first.id, pruningLinksIn: context)
        #expect(store.device(forTarget: target.id) == device, "Another rule still names the device")
        store.delete(id: second.id, pruningLinksIn: context)
        #expect(store.device(forTarget: target.id) == nil, "No rule left on the device: the target stops following it")
    }

    @Test func pruningAtLaunchDropsLinksWhoseTargetDeviceOrRuleIsGone() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlertRuleStore(defaults: defaults)
        let (device, unnamed, gone) = (UUID(), UUID(), UUID())
        store.add(AlertRule(name: "Down", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device)))
        store.add(AlertRule(name: "Gone", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: gone)))
        let (live, deletedTarget, goneDevice, noRule) = (UUID(), UUID(), UUID(), UUID())
        store.link(target: live, to: device)
        store.link(target: deletedTarget, to: device)
        store.link(target: goneDevice, to: gone)
        store.link(target: noRule, to: unnamed)

        store.pruneLinks(targets: [live, goneDevice, noRule], devices: [device, unnamed])

        #expect(AlertRuleStore(defaults: defaults).device(forTarget: live) == device)
        for target in [deletedTarget, goneDevice, noRule] {
            #expect(store.device(forTarget: target) == nil)
        }
    }

    @Test func aTargetOnAnyInterfaceOfTheDeviceChecksIt() {
        let primary = UUID(), member = UUID()
        let atMember = NetworkTarget(name: "Wi-Fi", host: "192.168.77.61", targetProtocol: .icmp)
        let linkedToMember = NetworkTarget(name: "Linked", host: "10.9.9.9", targetProtocol: .icmp)
        func links(_ id: UUID) -> UUID? { id == linkedToMember.id ? member : nil }
        let members: Set = [primary, member]
        let addresses: Set = ["192.168.77.60", "192.168.77.61"]
        for target in [atMember, linkedToMember] {
            #expect(PlainRuleMacViewModel.isMonitored(
                deviceID: primary, address: "192.168.77.60", targets: [target], linkedDevice: links, memberIDs: members, addresses: addresses
            ))
            #expect(!PlainRuleMacViewModel.isMonitored(deviceID: primary, address: "192.168.77.60", targets: [target], linkedDevice: links))
        }
    }

    @Test func theEditorAndTheDraftAgreeOnWhichTargetChecksADevice() async throws {
        let device = nas()
        let other = UUID()
        let linkedElsewhere = NetworkTarget(name: "Old", host: device.ipAddress, targetProtocol: .icmp)
        let unlinked = NetworkTarget(name: "NAS", host: device.ipAddress, targetProtocol: .icmp)
        func links(_ id: UUID) -> UUID? { id == linkedElsewhere.id ? other : nil }
        #expect(!PlainRuleMacViewModel.isMonitored(deviceID: device.id, address: device.ipAddress, targets: [linkedElsewhere],
                                                   linkedDevice: links),
                "A target linked to another device doesn't count, even at this address")
        #expect(PlainRuleMacViewModel.isMonitored(deviceID: device.id, address: device.ipAddress, targets: [unlinked],
                                                  linkedDevice: links))
        unlinked.isEnabled = false
        #expect(!PlainRuleMacViewModel.isMonitored(deviceID: device.id, address: device.ipAddress, targets: [unlinked],
                                                   linkedDevice: links))

        let model = viewModel()
        model.text = nasSentence
        await model.submit(devices: [device], targets: [linkedElsewhere], isScanning: false, linkedDevice: links)
        #expect(model.draft?.hasTarget == false, "The draft offers a target, as the editor would warn")
        #expect(model.draft?.offersTarget == true)
    }

    // MARK: - #576

    /// "Tell me when the NAS goes offline" (no duration) with its target. The NAS goes down and a
    /// phone takes its address before the target's next check, so the target never fails. The
    /// scan's report is the target's to make, and the target reports the NAS still offline: that
    /// alerts, once.
    @Test func aRuleWithoutADurationAlertsWhenAnotherDeviceTakesTheAddressBeforeTheTargetFails() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlertRuleStore(defaults: defaults)
        let device = nas()
        let phone = LocalDevice(ipAddress: "192.168.77.40", macAddress: "02:00:00:77:00:99", hostname: "phone", deviceType: .phone)
        phone.status = .offline
        store.add(AlertRule(name: "NAS offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device.id)))
        let target = UUID()
        store.link(target: target, to: device.id)
        let poster = ReviewPoster()
        let rules = alerts(store, defaults, poster, devices: [device, phone], active: [target])

        check(rules, target, reachable: true)
        device.status = .offline
        phone.status = .online
        rules.handle(deviceChanges: [scanOffline(device)], devices: [device, phone], networkID: nil)
        #expect(poster.requests.isEmpty, "The target reports the NAS's outage")
        check(rules, target, reachable: true)
        check(rules, target, reachable: true)

        #expect(poster.requests.map(\.content.title) == ["NAS offline"])
        #expect(poster.requests.first?.content.body == "uitest-nas went offline")
    }

    private func scanOnline(_ device: LocalDevice) -> DeviceChangeEvent {
        .cameOnline(DeviceObservation(ipAddress: device.ipAddress, macAddress: device.macAddress, name: device.hostname, deviceID: device.id))
    }

    /// PR #684 review, through the app's own emitters: the NAS's outage seen only as "address
    /// taken" ends when the scan sees the NAS back (its target never went down, so it reports no
    /// recovery). Off, on, off: one alert per outage.
    @Test func aTakenAddressOutageEndsWhenTheScanSeesTheDeviceBack() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlertRuleStore(defaults: defaults)
        let device = nas()
        let phone = LocalDevice(ipAddress: "192.168.77.40", macAddress: "02:00:00:77:00:99", hostname: "phone", deviceType: .phone)
        phone.status = .offline
        store.add(AlertRule(name: "NAS offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device.id)))
        let target = UUID()
        store.link(target: target, to: device.id)
        let poster = ReviewPoster()
        let rules = alerts(store, defaults, poster, devices: [device, phone], active: [target])

        check(rules, target, reachable: true)
        device.status = .offline
        phone.status = .online
        rules.handle(deviceChanges: [scanOffline(device)], devices: [device, phone], networkID: nil)
        check(rules, target, reachable: true)
        // The phone at the NAS's address is seen by a scan: another device, so the NAS's outage goes on.
        rules.handle(deviceChanges: [scanOnline(phone)], devices: [device, phone], networkID: nil)
        check(rules, target, reachable: true)
        #expect(poster.requests.count == 1, "Outage 1, seen as the address taken")

        // The NAS is back: the scan sees it, and the target's check is answered by it.
        device.status = .online
        phone.status = .offline
        rules.handle(deviceChanges: [scanOnline(device)], devices: [device, phone], networkID: nil)
        check(rules, target, reachable: true)
        // Outage 2: the target's check fails.
        device.status = .offline
        check(rules, target, reachable: false, down: true)
        check(rules, target, reachable: false)

        #expect(poster.requests.map(\.content.title) == ["NAS offline", "NAS offline"])
    }

    /// The other ordering: the target is failing for the NAS when a scan sees the NAS back (one
    /// service answers). The target's next failed check is the same outage; the target's own
    /// recovery ends it. Off, on, off: one alert per outage.
    @Test func aScanRecoveryWhileTheTargetFailsIsTheSameOutage() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AlertRuleStore(defaults: defaults)
        let device = nas()
        store.add(AlertRule(name: "NAS offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device.id)))
        let target = UUID()
        store.link(target: target, to: device.id)
        let poster = ReviewPoster()
        let rules = alerts(store, defaults, poster, devices: [device], active: [target])

        check(rules, target, reachable: true)
        device.status = .offline
        check(rules, target, reachable: false, down: true)
        device.status = .online
        rules.handle(deviceChanges: [scanOnline(device)], devices: [device], networkID: nil)
        check(rules, target, reachable: false)
        #expect(poster.requests.count == 1, "Still the first outage")

        check(rules, target, reachable: true, up: true)
        device.status = .offline
        check(rules, target, reachable: false, down: true)
        #expect(poster.requests.map(\.content.title) == ["NAS offline", "NAS offline"])
    }

    /// Editing a rule from the NAS to another device: the NAS's target stops following the NAS
    /// (#576). A rule on another interface of the device keeps the link.
    @Test func editingARuleOntoAnotherDeviceRemovesItsTargetsLink() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self, LocalDevice.self])
        let container = try ModelContainer(for: schema, configurations: [
            ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        ])
        let context = container.mainContext
        let device = nas()
        let wifi = LocalDevice(ipAddress: "192.168.77.41", macAddress: "02:00:00:77:00:41", hostname: "uitest-nas", deviceType: .storage)
        let group = UUID()
        for member in [device, wifi] {
            member.deviceGroupID = group
            member.groupPrimaryID = device.id
        }
        let printer = LocalDevice(ipAddress: "192.168.77.50", macAddress: "02:00:00:77:00:50", hostname: "uitest-printer", deviceType: .printer)
        let target = NetworkTarget(name: "NAS", host: device.ipAddress, targetProtocol: .icmp)
        [device, wifi, printer].forEach(context.insert)
        context.insert(target)
        try context.save()
        let store = AlertRuleStore(defaults: defaults)
        var rule = AlertRule(name: "NAS offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: wifi.id))
        store.add(rule)
        store.link(target: target.id, to: device.id)

        rule.name = "Storage offline"
        store.update(rule, pruningLinksIn: context)
        #expect(store.device(forTarget: target.id) == device.id, "The rule still names the NAS, by another interface")

        rule.conditions.deviceID = printer.id
        store.update(rule, pruningLinksIn: context)
        #expect(store.device(forTarget: target.id) == nil, "No rule names the NAS: its target stops following it")
    }

    /// A stale row of another device at the address a linked target's device had: the draft for it
    /// agrees with the editor that no target checks it, and its note quotes the interval of the
    /// target it would add, not the linked target's (#576).
    @Test func theDraftForAStaleRowAtALinkedDevicesAddressHasNoTarget() async throws {
        let device = nas()
        let stale = LocalDevice(ipAddress: device.ipAddress, macAddress: "02:00:00:77:00:98", hostname: "uitest-nas-old", deviceType: .storage)
        let linked = NetworkTarget(name: "NAS", host: device.ipAddress, targetProtocol: .icmp, checkInterval: 120)
        func links(_ id: UUID) -> UUID? { id == linked.id ? device.id : nil }
        #expect(!PlainRuleMacViewModel.isMonitored(deviceID: stale.id, address: stale.ipAddress, targets: [linked], linkedDevice: links))

        let model = viewModel()
        model.text = nasSentence
        await model.submit(devices: [device, stale], targets: [linked], isScanning: false, linkedDevice: links)
        guard case let .pickDevice(choices)? = model.composer.outcome, let old = choices.first(where: { $0.id == stale.id }) else {
            Issue.record("expected a choice between the two NAS rows")
            return
        }
        model.choose(old)

        #expect(model.draft?.device?.id == stale.id)
        #expect(model.draft?.hasTarget == false, "As the editor says")
        #expect(model.addsTarget)
        #expect(model.notes.contains { $0.contains("checks it every 30 seconds") }, "\(model.notes)")
    }
}

extension PlainRuleSaveFailurePageTests {
    enum Existing: String, CaseIterable {
        case addedWhileDraftOpen, pingAndWeb, oldPhoneRow
        case linkedAlready, linkedElsewhere, gateway, gatewayAddedLate, gatewayOff, tvSeenLast, seenTogether, otherNetwork, separatedLate, unreadable
    }

    @MainActor private struct Rig {
        let url = FileManager.default.temporaryDirectory.appending(path: "nm-1242-\(UUID().uuidString).store")
        let defaults: UserDefaults
        let container: ModelContainer
        let store: AlertRuleStore
        let model = PlainRuleMacViewModel(parser: FixedRuleIntentParser.uiTest, timing: RuleTiming(targetCheckInterval: 30))
        let nas = LocalDevice(ipAddress: "192.0.2.40", macAddress: "02:00:00:00:00:40", hostname: "NAS", deviceType: .storage)

        @MainActor init() throws {
            defaults = try #require(UserDefaults(suiteName: url.lastPathComponent))
            container = try MacPersistence.makeOutcome(storeURL: url, inMemory: false).store
            HostedPageStores.keep(container)
            store = AlertRuleStore(defaults: defaults)
            container.mainContext.insert(nas)
        }

        @MainActor mutating func group() throws -> LocalDevice {
            let second = LocalDevice(ipAddress: "192.0.2.41", macAddress: "02:00:00:00:00:41", hostname: "NAS", deviceType: .storage)
            container.mainContext.insert(second)
            try container.mainContext.save()
            _ = try DeviceGroupWriter(container: container).groupForUser([nas.id, second.id], primary: nas.id)
            return second
        }

        @MainActor func rows() throws -> [LocalDevice] { try container.mainContext.fetch(FetchDescriptor<LocalDevice>()) } // Also refreshes.

        @MainActor func movedHost(_ id: UUID, at ip: String) throws -> String? {
            let service = NotificationService(poster: ReviewPoster(), defaults: defaults)
            let current = try rows() // A failed read must not look like "not moved".
            return MacRuleAlerts(store: store, service: service, defaults: defaults) { (current, nil) }.movedHost(forTarget: id, checkedAt: ip)
        }

        @MainActor func add(_ name: String, _ kind: TargetProtocol = .icmp, on: Bool = true, linkedTo: UUID? = nil, at host: String? = nil) throws {
            let target = NetworkTarget(name: name, host: host ?? nas.ipAddress, targetProtocol: kind)
            target.isEnabled = on
            container.mainContext.insert(target)
            try container.mainContext.save()
            if let linkedTo { store.link(target: target.id, to: linkedTo) }
        }

        @MainActor func draft() async throws {
            try container.mainContext.save()
            model.text = "Tell me if the NAS is down for more than five minutes"
            let targets = try container.mainContext.fetch(FetchDescriptor<NetworkTarget>())
            try await model.submit(devices: rows(), targets: targets, isScanning: false, linkedDevice: store.device(forTarget:))
        }

        @MainActor func confirm() { model.confirm(store: store, context: container.mainContext, session: nil) }

        @MainActor func targets() throws -> [NetworkTarget] { try ModelContext(container).fetch(FetchDescriptor<NetworkTarget>()) }
    }

    @Test(arguments: Existing.allCases)
    func confirmLinksOnlyTheDevicesOwnTarget(_ existing: Existing) async throws {
        var rig = try Rig()
        let second = existing == .separatedLate ? try rig.group() : nil
        let other = LocalDevice(ipAddress: rig.nas.ipAddress, macAddress: "02:00:00:00:00:99", hostname: "other", deviceType: .phone)
        other.lastSeen = rig.nas.lastSeen.addingTimeInterval(existing == .tvSeenLast ? 60 : existing == .seenTogether ? 0 : -60)
        if existing == .otherNetwork { other.networkProfileID = UUID() }
        if [.oldPhoneRow, .tvSeenLast, .seenTogether, .otherNetwork].contains(existing) { rig.container.mainContext.insert(other) }
        switch existing {
        case .addedWhileDraftOpen, .gatewayAddedLate, .separatedLate: break
        case .pingAndWeb:
            try rig.add("A web check", .https)
            try rig.add("B ping")
        case .linkedAlready:
            try rig.add("A ping")
            try rig.add("Z linked", linkedTo: rig.nas.id)
        case .linkedElsewhere: try rig.add("Theirs", linkedTo: UUID())
        case .gateway: try rig.add("Gateway")
        case .gatewayOff: try rig.add("Gateway", on: false)
        case .oldPhoneRow, .tvSeenLast, .seenTogether, .otherNetwork, .unreadable: try rig.add("B ping")
        }
        try await rig.draft()
        let late = existing == .gatewayAddedLate ? "Gateway" : "B ping"
        if [.addedWhileDraftOpen, .gatewayAddedLate, .separatedLate].contains(existing) { try rig.add(late, at: second?.ipAddress) }
        if let second { _ = try DeviceGroupWriter(container: rig.container).ungroupForUser(second.id) } // Draft still open.
        if existing == .unreadable { try sql("ALTER TABLE ZNETWORKTARGET RENAME TO ZHIDDEN", at: rig.url) }
        rig.confirm()
        if existing == .unreadable { try sql("ALTER TABLE ZHIDDEN RENAME TO ZNETWORKTARGET", at: rig.url) }

        let linked = try rig.targets().filter { [rig.nas.id, second?.id ?? rig.nas.id].contains(rig.store.device(forTarget: $0.id)) }.map(\.name)
        let expected: [Existing: [String]] = [
            .linkedAlready: ["Z linked"], .linkedElsewhere: ["NAS"], .gatewayAddedLate: ["NAS"], .gatewayOff: ["Gateway"],
            .gateway: [], .tvSeenLast: [], .seenTogether: [], .otherNetwork: [], .separatedLate: ["NAS"], .unreadable: []
        ]
        #expect(linked == expected[existing] ?? ["B ping"])
        if existing == .addedWhileDraftOpen { #expect(try rig.targets().count == 1) }
        #expect(rig.store.rules.count == 1)
    }

    @Test(arguments: ["CREATE TRIGGER off BEFORE UPDATE ON ZNETWORKTARGET BEGIN SELECT 1 FROM missing; END",
                      "ALTER TABLE ZNETWORKTARGET RENAME TO ZHIDDEN"])
    func aTurnedOffTargetStaysOffUntilItCanBeSaved(_ fault: String) async throws {
        let rig = try Rig()
        try rig.add("B ping", on: false)
        try await rig.draft()
        try sql(fault, at: rig.url)
        rig.confirm()
        #expect(rig.model.saveFailed && rig.store.rules.isEmpty)
        try sql(fault.hasPrefix("CREATE") ? "DROP TRIGGER off" : "ALTER TABLE ZHIDDEN RENAME TO ZNETWORKTARGET", at: rig.url)
        try rig.container.mainContext.save() // What autosave would write after a Cancel.
        #expect(try rig.targets().map(\.isEnabled) == [false])
        rig.confirm()
        #expect(try rig.targets().map { $0.isEnabled && rig.store.device(forTarget: $0.id) == rig.nas.id } == [true])
    }

    @Test(.timeLimit(.minutes(2))) func aTargetAddedBeforeTheRuleFollowsTheDevice() async throws {
        let rig = try Rig()
        try rig.add("NAS")
        let targets = try rig.targets()
        let page = HostedWindow()
        page.window.setContentSize(NSSize(width: 650, height: 460))
        HostedWindow.readTextAsAccessibility(true)
        defer { page.close() }
        defer { HostedWindow.readTextAsAccessibility(false) }
        page.show(Form {
            PlainRuleSection(viewModel: rig.model, networkID: nil, targets: targets, isScanning: false, isMonitoring: true) { rig.confirm() }
        }.modelContainer(rig.container).environment(rig.store))
        rig.model.text = "Tell me if the NAS is down for more than five minutes"
        try await press("rules_button_parse", on: page)
        try await press("rules_button_confirm", on: page)
        try await HostedWindow.waitUntil("The draft closed") { rig.model.draft == nil }

        rig.nas.ipAddress = "192.0.2.41"
        #expect(try rig.movedHost(#require(targets.first).id, at: "192.0.2.40") == "192.0.2.41")
    }

    @Test func aTargetStaysWithItsInterfaceWhenItIsSeparatedLater() async throws {
        var rig = try Rig()
        let second = try rig.group()
        try rig.add("Second port", at: second.ipAddress)
        try await rig.draft()
        rig.confirm()
        let id = try #require(rig.targets().first { rig.store.device(forTarget: $0.id) == second.id }).id // Linked to its interface.
        _ = try DeviceGroupWriter(container: rig.container).ungroupForUser(second.id) // "Not the same device"
        #expect(try rig.movedHost(id, at: second.ipAddress) == nil)
    }
}
