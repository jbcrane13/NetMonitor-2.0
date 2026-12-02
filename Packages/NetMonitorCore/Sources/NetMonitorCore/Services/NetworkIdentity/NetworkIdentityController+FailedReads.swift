import Foundation

/// The failed reads of the identity file of `NetworkIdentityController` (#645 round 8, #648).
extension NetworkIdentityController {
    /// The file couldn't be read: fail closed (round 8, #648). A second failed read before a commit-time
    /// check reads it again moves to the damaged state, with its recovery card; true when it did.
    func noteUnreadable() -> Bool {
        unreadableChecks += 1
        guard unreadableChecks > 1 else { return false }
        Self.logger.error("Network identity file unreadable twice: paused")
        store.pauseAsDamaged()
        syncStoreState()
        return true
    }

    /// The file was read: failed reads count from zero again.
    func noteReadable() {
        unreadableChecks = 0
    }
}
