import NetMonitorCore
import SwiftUI

/// What the app does when its scene comes back from the background (#709, #718).
///
/// SwiftUI reports a return as two changes, background -> inactive then inactive -> active, so no
/// single change is "background to active": this remembers the background until the scene is active
/// again. Becoming inactive and active without the background between (Control Centre, a system
/// prompt) is not a return. A scene that starts in the background (a background task or intent
/// launched the app) is first heard of as a change from it.
///
/// One return is neither a join nor a scan: the one from a Shortcuts trip the app started for a
/// Wi-Fi reading (#569), when that reading arrived. Whether it did can be known only after the scene
/// is active, so a return during a trip is held until the trip is over.
@MainActor
final class ForegroundReturn {
    /// The app's one: its scene and every Shortcuts trip report to it.
    static let shared = ForegroundReturn(joinClock: .shared)

    private let joinClock: NetworkJoinClock
    private let now: () -> Date
    private var wasInBackground = false
    /// How long after its reading arrived a trip's return is still taken for that trip's.
    private static let readingExcuses: TimeInterval = 5
    private var tripsUnderWay = 0
    /// When a trip's reading arrived with the scene not active yet: that return is the trip's.
    private var readingArrived: Date?
    /// The refresh of a return made while a trip is under way: run if no reading arrives.
    private var heldRefresh: (() -> Void)?

    init(joinClock: NetworkJoinClock, now: @escaping () -> Date = Date.init) {
        self.joinClock = joinClock
        self.now = now
    }

    /// The app is about to open Shortcuts for a Wi-Fi reading (`ShortcutsWiFiProvider`).
    func shortcutsTripBegan() {
        // A return still held is an earlier trip's: this one's reading says nothing about it.
        settleHeldReturn()
        tripsUnderWay += 1
    }

    /// The trip's wait is over: its reading arrived, or it timed out (the user cancelled, or the
    /// shortcut is missing or failed; Shortcuts reports none of these to the app).
    func shortcutsTripEnded(withReading: Bool) {
        tripsUnderWay -= 1
        if withReading {
            heldRefresh = nil
            readingArrived = wasInBackground ? now() : nil
        } else if tripsUnderWay == 0 {
            settleHeldReturn()
        }
    }

    /// The held return was an ordinary one: a join, then its scan.
    private func settleHeldReturn() {
        guard let refresh = heldRefresh else { return }
        heldRefresh = nil
        joinClock.noteResume()
        refresh()
    }

    /// The scene moved from `previous` to `phase`.
    /// - Parameters:
    ///   - networkChanged: re-detects the local network whenever the scene is active, since a change
    ///     while the app was suspended may never reach the path monitor; true when the phone is on
    ///     another network, whose scan the network change starts itself.
    ///   - refresh: starts a scan after a return onto the same network.
    func sceneChanged(from previous: ScenePhase, to phase: ScenePhase, networkChanged: () -> Bool, refresh: @escaping () -> Void) {
        if previous == .background || phase == .background {
            wasInBackground = true
            // The return from this absence stands in for one still held.
            heldRefresh = nil
        }
        switch phase {
        case .active:
            let returned = wasInBackground
            let broughtReading = readingArrived.map { now().timeIntervalSince($0) <= Self.readingExcuses } ?? false
            wasInBackground = false
            readingArrived = nil
            let fromShortcuts = returned && (broughtReading || tripsUnderWay > 0)
            // First: the phone may be on another LAN with the same path, so the return counts as a
            // join (#579, #628). A scan started before it would be dropped as the old network's.
            if returned, !fromShortcuts {
                joinClock.noteResume()
            }
            if networkChanged() {
                // Another network is a join whatever the phone was away for. Its scan has not started.
                if fromShortcuts {
                    joinClock.noteResume()
                }
            } else if fromShortcuts {
                heldRefresh = broughtReading ? nil : refresh
            } else if returned {
                refresh()
            }
        default:
            break
        }
    }
}
