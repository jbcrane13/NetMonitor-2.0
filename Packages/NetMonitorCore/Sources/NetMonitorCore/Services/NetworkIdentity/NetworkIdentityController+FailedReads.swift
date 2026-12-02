import Foundation

/// The failed reads of the identity file of `NetworkIdentityController` (#645 round 8, #648), and the
/// match stamp, whose update is where a cached identification meets the file.
extension NetworkIdentityController {
    /// The file couldn't be read: fail closed (round 8, #648). A second failed read in a row, with no
    /// successful read between, moves to the damaged state, with its recovery card; true when it did.
    /// One unreadable moment seen again by the detection it asked for at once counts once: only a
    /// failure at least half the retry delay after the last counted one (a scheduled retry) counts.
    func noteUnreadable() -> Bool {
        let time = now()
        let gap = (Double(retryDelay.components.seconds) + Double(retryDelay.components.attoseconds) * 1e-18) / 2
        if let last = lastUnreadableAt, time.timeIntervalSince(last) < gap {
            return false
        }
        lastUnreadableAt = time
        unreadableChecks += 1
        guard unreadableChecks > 1 else { return false }
        Self.logger.error("Network identity file unreadable twice: paused")
        store.pauseAsDamaged()
        syncStoreState()
        return true
    }

    /// The file was read (a commit-time check, an update, a conflict's reload or a start over): failed
    /// reads count from zero again.
    func noteReadable() {
        unreadableChecks = 0
        lastUnreadableAt = nil
    }

    /// Stamps the approval that identified the network, at most hourly, for eviction. False when the
    /// file couldn't be read or the store paused (#648): what this copy has cached may be stale, so it
    /// isn't published.
    func noteMatched(_ key: RouterKey, group: NetworkGroup) -> Bool {
        let time = now()
        guard let approval = store.contents.approvals.first(where: { $0.group == group && $0.key == key }),
              (approval.lastMatched ?? .distantPast) < time.addingTimeInterval(-3600) else { return true }
        do {
            try store.update { contents in
                if let index = contents.approvals.firstIndex(of: approval) {
                    contents.approvals[index].lastMatched = time
                }
            }
            noteReadable()
        } catch is NetworkIdentityStore.Conflict {
            // Another copy changed the file: the resolution just made may be stale. Resolve again.
            noteReadable()
            lastWriteConflicted = true
        } catch is NetworkIdentityStore.Unreadable {
            _ = noteUnreadable()
            return false
        } catch is NetworkIdentityStore.Paused {
            // A newer build's or a damaged file: nothing cached may be published (#648 review).
            syncStoreState()
            return false
        } catch {
            Self.logger.error("Couldn't stamp the matched approval")
        }
        return true
    }
}
