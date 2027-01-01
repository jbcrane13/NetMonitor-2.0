import AppKit
import NetMonitorCore
import SwiftData
import SwiftUI
import Testing
@testable import NetMonitor_macOS

@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct DevicePageTargetLinkTests {
    enum RuleMatch: CaseIterable { case device, interface, mainRow, none, unrelated, typed, failedSave }

    @Test(arguments: RuleMatch.allCases)
    func addToTargetsFromTheDevicePage(_ match: RuleMatch) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "nm-1250-\(UUID().uuidString).store")
        let defaults = try #require(UserDefaults(suiteName: url.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: url.lastPathComponent) }
        let container = try MacPersistence.makeOutcome(storeURL: url, inMemory: match != .failedSave).store
        HostedPageStores.keep(container)
        let context = container.mainContext
        // Two interfaces, `other` seen last: the rule names it, or the main row, which is the one "Describe a rule" saves.
        let grouped = match == .interface || match == .mainRow
        let device = LocalDevice(ipAddress: "192.0.2.40", macAddress: "02:00:00:00:00:40", hostname: "Studio NAS")
        let other = LocalDevice(ipAddress: grouped ? "192.0.2.42" : device.ipAddress, macAddress: "02:00:00:00:00:42")
        device.lastSeen = Date.now.addingTimeInterval(-60)
        other.lastSeen = device.lastSeen.addingTimeInterval(30)
        let group = grouped ? UUID() : nil
        for row in [device, other] {
            row.deviceGroupID = group
            row.groupPrimaryID = group.map { _ in device.id }
            context.insert(row)
        }
        try context.save()
        let rules = AlertRuleStore(defaults: defaults)
        let namedID = match == .interface || match == .unrelated ? other.id : device.id
        let conditions = match == .typed ? AlertRuleConditions(device: device.ipAddress) : AlertRuleConditions(deviceID: namedID)
        let rule = AlertRule(name: "Studio NAS offline", isEnabled: match != .interface, trigger: .wentOffline, conditions: conditions)
        if match != .none { rules.add(rule) }
        let page = HostedWindow()
        HostedWindow.readTextAsAccessibility(true)
        defer { page.close() }
        defer { HostedWindow.readTextAsAccessibility(false) }
        page.show(DeviceDetailView(device: device).environment(rules).modelContainer(container))
        try await HostedWindow.waitUntil("Add to Targets is shown") { page.element("deviceDetail_button_addToTargets") != nil }
        if match == .failedSave {
            let sql = "CREATE TRIGGER fail_add BEFORE INSERT ON ZNETWORKTARGET BEGIN SELECT 1 FROM missing; END"
            let sqlite = try Process.run(URL(filePath: "/usr/bin/sqlite3"), arguments: [url.path, sql])
            sqlite.waitUntilExit()
            try #require(sqlite.terminationStatus == 0)
        }
        _ = page.element("deviceDetail_button_addToTargets")?.perform(NSSelectorFromString("accessibilityPerformPress"))
        let response = match == .failedSave ? "Failed to add target" : "Successfully added"
        try await HostedWindow.waitUntil("The device page answers Add to Targets") { page.dialogTexts.contains { $0.contains(response) } }
        let targets = try context.fetch(FetchDescriptor<NetworkTarget>())
        let expectedLink = grouped ? other.id : match == .device ? device.id : nil
        if grouped { #expect(targets.first?.host == other.ipAddress) }
        #expect(targets.map { rules.device(forTarget: $0.id) } == (match == .failedSave ? [] : [expectedLink]))
        if match == .failedSave { #expect(defaults.dictionary(forKey: AlertRuleStore.targetDevicesKey) == nil) }
        guard match == .device, let target = targets.first else { return }
        let frame = try #require(page.window.attachedSheet?.contentView?.superview)
        let bitmap = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        let picture = url.appendingPathExtension("png")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: picture)
        print("PICTURE \(picture.path)")
        device.ipAddress = "192.0.2.41"
        let poster = GroupEventPoster()
        let dispatcher = MacAlertDispatcher(service: .init(poster: poster, defaults: defaults), store: rules, defaults: defaults) { ([device], nil) }
        let stub = DownCheck()
        let session = MonitoringSession(modelContext: context, anyHTTPService: stub, anyICMPService: stub, anyTCPService: stub, defaults: defaults)
        dispatcher.attach(to: session, discovery: nil)
        session.startMonitoring()
        defer { session.stopMonitoring() }
        try await HostedWindow.waitUntil("The target goes down") { poster.requests.contains { $0.content.title == "Target Down" } }
        await session.stopMonitoringAndWait()
        #expect(target.host == "192.0.2.41")
        #expect(poster.requests.filter { $0.content.title == "Target Down" }.compactMap { $0.content.userInfo["host"] as? String } == ["192.0.2.41"])
        #expect(poster.requests(for: rule).count == 1)
        rules.delete(id: rule.id, pruningLinksIn: context, storeIsDegraded: false)
        #expect(rules.device(forTarget: target.id) == nil)
    }
}

private actor DownCheck: NetMonitor_macOS.NetworkMonitorService {
    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        MeasurementResult(targetID: request.id, timestamp: Date(), latency: nil, isReachable: false, errorMessage: nil)
    }
}
