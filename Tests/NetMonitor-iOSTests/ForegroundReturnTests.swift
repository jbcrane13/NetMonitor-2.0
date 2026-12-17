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
