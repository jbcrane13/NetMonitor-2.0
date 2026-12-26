import AppKit
import NetMonitorCore
import SwiftData
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// Deleting a rule keeps the target links other rules on a grouped device rely on (#690). The
/// fixture is `DeviceGroupReaderTests`' group: an Ethernet primary and a Wi-Fi member.
@Suite("Deleting a rule keeps another rule's target link (#690)", .serialized)
@MainActor
struct RuleDeleteLinkTests {
    @MainActor private struct Setup {
        let group: DeviceGroupReaderTests.Fixture
        let store: AlertRuleStore
        let defaults: UserDefaults
        let suite: String
        /// The monitoring target at the Wi-Fi address, linked to the Wi-Fi row.
        let target: UUID

        var link: UUID? { store.device(forTarget: target) }
    }

    /// Never the standard defaults: they hold the user's real rules.
    private func setUp(_ rules: (DeviceGroupReaderTests.Fixture) -> [AlertRule]) throws -> Setup {
        let group = try DeviceGroupReaderTests().makeGroup()
        let suite = "RuleDeleteLinkTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let store = AlertRuleStore(defaults: defaults)
        rules(group).forEach(store.add)
        let target = NetworkTarget(name: "Studio", host: DeviceGroupReaderTests.memberIP, targetProtocol: .icmp)
        group.context.insert(target)
        try group.context.save()
        store.link(target: target.id, to: group.member.id)
        return Setup(group: group, store: store, defaults: defaults, suite: suite, target: target.id)
    }

    private func down(_ name: String, _ device: UUID) -> AlertRule {
        AlertRule(name: name, trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: device))
    }

    /// The first rule made the target; the second, on the grouped device, reuses it and links nothing.
    @Test func deletingTheRuleThatMadeALinkKeepsItForAnotherRuleOnTheDevice() throws {
        let setup = try setUp { [down("Wi-Fi down", $0.member.id), down("Studio down", $0.primary.id)] }
        defer { setup.defaults.removePersistentDomain(forName: setup.suite) }
        let (first, second) = (setup.store.rules[0], setup.store.rules[1])

        setup.store.delete(id: first.id, pruningLinksIn: setup.group.context)
        #expect(setup.link == setup.group.member.id)

        setup.store.delete(id: second.id, pruningLinksIn: setup.group.context)
        #expect(setup.link == nil, "No rule left on the device")
    }

    @Test func deletingAnUnrelatedRuleKeepsALinkToAnotherInterfaceOfARulesDevice() throws {
        let setup = try setUp { [down("Studio down", $0.primary.id), down("Printer down", UUID())] }
        defer { setup.defaults.removePersistentDomain(forName: setup.suite) }
        let (studio, printer) = (setup.store.rules[0], setup.store.rules[1])

        setup.store.delete(id: printer.id, pruningLinksIn: setup.group.context)
        #expect(setup.link == setup.group.member.id)

        setup.store.delete(id: studio.id, pruningLinksIn: setup.group.context)
        #expect(setup.link == nil, "No rule left on the device")
    }

    /// The Rules tab as a user uses it: the first rule's trash button is pressed.
    @Test func theRulesTabsDeleteButtonKeepsTheLinkTheOtherRuleUses() async throws {
        let setup = try setUp { [down("Wi-Fi down", $0.member.id), down("Studio down", $0.primary.id)] }
        readAsAccessibility(true)
        let hosted = HostedWindow()
        defer {
            hosted.close()
            readAsAccessibility(false)
            setup.defaults.removePersistentDomain(forName: setup.suite)
        }
        hosted.show(RulesSettingsView().environment(setup.store).modelContainer(setup.group.container))
        let trash = "rules_button_delete_\(setup.store.rules[0].id.uuidString)"

        try await HostedWindow.waitUntil("the trash button is on screen") { hosted.control(trash) != nil }
        _ = hosted.control(trash)?.perform(NSSelectorFromString("accessibilityPerformPress"))
        try await HostedWindow.waitUntil("the rule is gone from the screen") { hosted.control(trash) == nil }

        #expect(setup.store.rules.map(\.name) == ["Studio down"])
        #expect(setup.link == setup.group.member.id)
    }

    private func readAsAccessibility(_ on: Bool) {
        NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: on as NSNumber, with: "AXEnhancedUserInterface"
        )
    }
}

extension HostedWindow {
    /// The control with this accessibility identifier, as an assistive client finds it.
    fileprivate func control(_ identifier: String) -> NSObject? {
        var queue: [Any] = [window]
        var visited = Set<ObjectIdentifier>()
        while let next = queue.popLast() {
            guard let object = next as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { continue }
            func value(_ name: String) -> Any? {
                let selector = NSSelectorFromString(name)
                return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
            }
            if value("accessibilityIdentifier") as? String == identifier {
                return object
            }
            queue += value("accessibilityChildren") as? [Any] ?? []
            queue += (object as? NSView)?.subviews ?? []
        }
        return nil
    }
}
