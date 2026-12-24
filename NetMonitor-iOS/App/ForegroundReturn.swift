import NetMonitorCore
import SwiftUI

/// What the app does when its scene comes back from the background (#709, #718).
///
/// SwiftUI reports a return as two changes, background -> inactive then inactive -> active, so no
/// single change is "background to active": this remembers the background until the scene is active
/// again. Becoming inactive and active without the background between (Control Centre, a system
/// prompt) is not a return. A scene that starts in the background (a background task or intent
/// launched the app) is first heard of as a change from it.
@MainActor
final class ForegroundReturn {
    private let joinClock: NetworkJoinClock
    private var wasInBackground = false

    init(joinClock: NetworkJoinClock) {
        self.joinClock = joinClock
    }

    /// The scene moved from `previous` to `phase`.
    /// - Parameters:
    ///   - networkChanged: re-detects the local network whenever the scene is active, since a change
    ///     while the app was suspended may never reach the path monitor; true when the phone is on
    ///     another network, whose scan the network change starts itself.
    ///   - refresh: starts a scan after a return onto the same network.
    func sceneChanged(from previous: ScenePhase, to phase: ScenePhase, networkChanged: () -> Bool, refresh: () -> Void) {
        if previous == .background || phase == .background {
            wasInBackground = true
        }
        switch phase {
        case .active:
            let returned = wasInBackground
            wasInBackground = false
            // First: the phone may be on another LAN with the same path, so the return counts as a
            // join (#579, #628). A scan started before it would be dropped as the old network's.
            if returned {
                joinClock.noteResume()
            }
            let changed = networkChanged()
            if returned, !changed {
                refresh()
            }
        default:
            break
        }
    }
}
