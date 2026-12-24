import NetMonitorCore
import SwiftUI
import Testing
@testable import NetMonitor_iOS

/// #709 and #718: what the app does when its scene comes back from the background.
@Suite("Foreground return")
@MainActor
struct ForegroundReturnTests {
    private let clock = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)

    private struct Outcome: Equatable {
        var resumes: UInt64
        var networkChecks = 0
        /// The join generation each refresh started at.
        var refreshes: [UInt64] = []
    }

    /// Feeds the phases the scene moves to, in order, starting from `first` (a foreground app).
    private func outcome(of phases: [ScenePhase], from first: ScenePhase = .active, networkChanged: Bool = false) -> Outcome {
        let handler = ForegroundReturn(joinClock: clock)
        var outcome = Outcome(resumes: 0)
        var previous = first
        for phase in phases {
            handler.sceneChanged(
                from: previous,
                to: phase,
                networkChanged: {
                    outcome.networkChecks += 1
                    return networkChanged
                },
                refresh: { outcome.refreshes.append(clock.generation.value) }
            )
            previous = phase
        }
        outcome.resumes = clock.generation.value
        return outcome
    }

    /// The sequence measured for #709 (iPhone 17 simulator, iOS 27.2): a return from the background
    /// arrives as background -> inactive, then inactive -> active. Main's condition
    /// (`previous == .background, phase == .active`) matched neither step.
    @Test func aReturnFromTheBackgroundIsOneResumeThenOneRefresh() {
        let result = outcome(of: [.inactive, .background, .inactive, .active])
        #expect(result.resumes == 1)
        #expect(result.refreshes == [1], "the scan starts after the resume, or the resume would drop it")
        #expect(result.networkChecks == 1)
    }

    @Test func inactiveInterruptionsAloneAreNotAReturn() {
        // Control Centre, a permission prompt, the app switcher opened and closed.
        let result = outcome(of: [.inactive, .active, .inactive, .active])
        #expect(result.resumes == 0)
        #expect(result.refreshes.isEmpty)
        #expect(result.networkChecks == 2, "the network is still checked whenever the app is active")
    }

    @Test func aColdLaunchBecomingActiveIsNotAReturn() {
        let result = outcome(of: [.active], from: .inactive)
        #expect(result.resumes == 0)
        #expect(result.refreshes.isEmpty)
    }

    @Test func aBounceBackToTheBackgroundBeforeActiveIsStillOneReturn() {
        let result = outcome(of: [.inactive, .background, .inactive, .background, .inactive, .active])
        #expect(result.resumes == 1)
        #expect(result.refreshes == [1])
    }

    @Test func aDirectMoveFromBackgroundToActiveIsAReturn() {
        let result = outcome(of: [.background, .active])
        #expect(result.resumes == 1)
        #expect(result.refreshes == [1])
    }

    @Test func aSceneThatStartedInTheBackgroundReturnsWhenItBecomesActive() {
        // A background task or intent launched the app; the user opens it later.
        let result = outcome(of: [.inactive, .active], from: .background)
        #expect(result.resumes == 1)
        #expect(result.refreshes == [1])
    }

    @Test func everyReturnCounts() {
        let trip: [ScenePhase] = [.inactive, .background, .inactive, .active]
        let result = outcome(of: trip + trip)
        #expect(result.resumes == 2)
        #expect(result.refreshes == [1, 2])
    }

    @Test func aReturnOntoAnotherNetworkLeavesTheScanToTheNetworkChange() {
        // The network change scans the new network itself; a second scan request would race it.
        let result = outcome(of: [.inactive, .background, .inactive, .active], networkChanged: true)
        #expect(result.resumes == 1)
        #expect(result.refreshes.isEmpty)
    }
}

/// #569, for now: coming back from a Shortcuts Wi-Fi reading is neither a join nor a scan, as
/// before #709 was fixed. Every other return is both.
@Suite("Foreground return from Shortcuts")
@MainActor
final class ShortcutsReturnTests {
    private let clock = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
    private var time = Date(timeIntervalSince1970: 1_800_000_000)
    private lazy var handler = ForegroundReturn(joinClock: clock, now: { [weak self] in self?.time ?? .distantFuture })
    private var phase = ScenePhase.active
    private var networkChanged = false
    private var networkChecks = 0
    /// The join generation each scan started at.
    private var scans: [UInt64] = []

    private var joins: UInt64 {
        clock.generation.value
    }

    private func move(_ phases: ScenePhase...) {
        for next in phases {
            handler.sceneChanged(
                from: phase,
                to: next,
                networkChanged: {
                    networkChecks += 1
                    return networkChanged
                },
                refresh: { [weak self] in
                    guard let self else { return }
                    scans.append(joins)
                }
            )
            phase = next
        }
    }

    private func leaveForShortcuts() {
        handler.shortcutsTripBegan()
        move(.inactive, .background)
    }

    @Test func aReadingThatArrivesBeforeTheSceneIsActiveIsNeitherAJoinNorAScan() {
        leaveForShortcuts()
        handler.shortcutsTripEnded(withReading: true)
        move(.inactive, .active)
        #expect(joins == 0)
        #expect(scans.isEmpty)
        #expect(networkChecks == 1, "the network is checked on every return")
    }

    @Test func aReadingThatArrivesAfterTheSceneIsActiveIsNeitherAJoinNorAScan() {
        leaveForShortcuts()
        move(.inactive, .active)
        handler.shortcutsTripEnded(withReading: true)
        #expect(joins == 0)
        #expect(scans.isEmpty)
        #expect(networkChecks == 1)
    }

    @Test(arguments: [true, false]) func theNextReturnAfterAReadingIsAnOrdinaryOne(readingFirst: Bool) {
        leaveForShortcuts()
        if readingFirst { handler.shortcutsTripEnded(withReading: true) }
        move(.inactive, .active)
        if !readingFirst { handler.shortcutsTripEnded(withReading: true) }
        move(.inactive, .background, .inactive, .active)
        #expect(joins == 1)
        #expect(scans == [1])
    }

    /// Shortcuts doesn't say that the user cancelled: the app hears of it when its wait ends.
    @Test func aReturnFromACancelledRunScansOnceTheWaitForItsReadingEnds() {
        leaveForShortcuts()
        move(.inactive, .active)
        #expect(joins == 0, "the reading may still arrive")
        #expect(scans.isEmpty)
        handler.shortcutsTripEnded(withReading: false)
        #expect(joins == 1)
        #expect(scans == [1], "the scan starts after the join, or the join would drop it")
    }

    @Test func aReturnAfterACancelledRunsWaitEndedScansAtOnce() {
        leaveForShortcuts()
        handler.shortcutsTripEnded(withReading: false)
        move(.inactive, .active)
        #expect(joins == 1)
        #expect(scans == [1])
    }

    @Test func leavingAgainWhileACancelledRunIsWaitedForStartsNoScanInTheBackground() {
        leaveForShortcuts()
        move(.inactive, .active, .inactive, .background)
        handler.shortcutsTripEnded(withReading: false)
        #expect(scans.isEmpty)
        move(.inactive, .active)
        #expect(joins == 1)
        #expect(scans == [1])
    }

    @Test func aSecondTripDoesNotHideTheReturnFromACancelledFirstOne() {
        leaveForShortcuts()
        move(.inactive, .active)
        // The first run was cancelled; its wait is not over when the user measures again.
        leaveForShortcuts()
        #expect(joins == 1)
        #expect(scans == [1])
        handler.shortcutsTripEnded(withReading: true)
        handler.shortcutsTripEnded(withReading: true)
        move(.inactive, .active)
        #expect(joins == 1)
        #expect(scans == [1])
    }

    /// Shortcuts beside the app on iPad, or a phone locked as the reading arrived.
    @Test func aReadingExcusesNoLaterReturn() {
        handler.shortcutsTripBegan()
        handler.shortcutsTripEnded(withReading: true)
        move(.inactive, .background, .inactive, .active)
        #expect(scans == [1], "the scene never left for that reading")

        leaveForShortcuts()
        handler.shortcutsTripEnded(withReading: true)
        time += 60
        move(.inactive, .active)
        #expect(scans == [1, 2], "a return a minute after the reading is not the trip's")
    }

    @Test func aReturnFromShortcutsOntoAnotherNetworkIsAJoin() {
        leaveForShortcuts()
        handler.shortcutsTripEnded(withReading: true)
        networkChanged = true
        move(.inactive, .active)
        #expect(joins == 1)
        #expect(scans.isEmpty, "the network change scans that network itself")
    }

    private var reading: ShortcutsWiFiReading {
        ShortcutsWiFiReading(
            ssid: "Test", bssid: "", rssi: -50, noise: -90, channel: 36, txRate: 0, rxRate: 0, wifiStandard: nil, timestamp: time
        )
    }

    /// The user ran the shortcut from the Shortcuts app or Siri: only a trip the app started is exempt.
    @Test func aReadingTheAppDidNotAskForLeavesTheReturnAnOrdinaryOne() async throws {
        let bridge = WiFiReadingBridge.makeForTesting()
        move(.inactive, .background)
        bridge.publish(reading) // what `SaveWiFiReadingIntent` does
        move(.inactive, .active)
        #expect(joins == 1)
        #expect(scans == [1])

        // Nor does a trip of the app's that is over exempt it.
        let provider = ShortcutsWiFiProvider(bridge: bridge, foregroundReturn: handler) { _ in true }
        #expect(try await provider.fetchWiFiSignal(timeout: 0.05) == nil)
        move(.inactive, .background)
        bridge.publish(reading)
        move(.inactive, .active)
        #expect(joins == 2)
        #expect(scans == [1, 2])
    }

    @Test func theProviderReportsItsTripWhetherOrNotAReadingArrives() async throws {
        let bridge = WiFiReadingBridge.makeForTesting()
        let provider = ShortcutsWiFiProvider(bridge: bridge, foregroundReturn: handler) { [weak self] _ in
            self?.move(.inactive, .background, .inactive, .active)
            return true
        }
        #expect(try await provider.fetchWiFiSignal(timeout: 0.05) == nil)
        #expect(scans == [1], "no reading came: an ordinary return")

        let waiting = Task { try await provider.fetchWiFiSignal(timeout: 5) }
        let reading = reading
        let publisher = Task {
            while !Task.isCancelled {
                bridge.publish(reading)
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        #expect(try await waiting.value?.rssi == -50)
        publisher.cancel()
        #expect(joins == 1)
        #expect(scans == [1])
    }
}
