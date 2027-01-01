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
