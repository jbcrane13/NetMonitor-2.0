import Foundation
import Testing
@testable import NetMonitorCore

/// #648 review round 1: Start over never rebuilds over a file it can't read; failed reads count only
/// in a row and once per blip; a paused match stamp never publishes.
extension NetworkIdentityControllerTests {
    /// A identified L; B moved keyA to N; two failed reads put A in the damaged state.
    private func damagedWhileBMovedKeyA() throws -> (TwoCopies, NetworkIdentityController, Data) {
        let copies = try twoCopies()
        let harness = Harness()
        harness.hint = .present(keyA)
        let identity = makeController(copies.store, harness)
        #expect(identity.resolveID(group: home, defaultID: copies.homeL) == copies.homeL)
        do { try copies.other.update(moveKeyA(to: copies.siteN)) } catch is NetworkIdentityStore.Conflict {
            try copies.other.update(moveKeyA(to: copies.siteN))
        }
        let written = try Data(contentsOf: copies.file)
        try setReadable(copies.file, false)
        #expect(!identity.authorizes(copies.homeL))
        _ = identity.resolveID(group: home, defaultID: copies.homeL)
        #expect(!identity.authorizes(copies.homeL))
        #expect(identity.isDamaged)
        return (copies, identity, written)
    }

    /// Item 1: Start over while the file still can't be read (and can't be repaired: round 2 restores a
    /// missing read permission itself) changes nothing and stays damaged; once it can be read, Start
    /// over loads the other copy's valid file.
    @Test func startOverNeverRebuildsOverAnUnreadableFile() throws {
        let (copies, identity, written) = try damagedWhileBMovedKeyA()
        try setReadable(copies.file, true)
        let kept = copies.file.deletingLastPathComponent().appending(path: "kept-elsewhere.json")
        try FileManager.default.moveItem(at: copies.file, to: kept)
        try FileManager.default.createDirectory(at: copies.file, withIntermediateDirectories: false)

        identity.startOver()

        #expect(identity.isDamaged)
        #expect(identity.startOverUnreadable, "the card asks to try again")
        try FileManager.default.removeItem(at: copies.file)
        try FileManager.default.moveItem(at: kept, to: copies.file)
        identity.startOver()
        #expect(!identity.isDamaged)
        #expect(!identity.startOverUnreadable)
        #expect(identity.resolveID(group: home, defaultID: copies.homeL) == copies.siteN)
        #expect(try Data(contentsOf: copies.file) == written)
    }

    /// Item 2, answer path: a failed answer, a successful Retry, then a failed commit read: not damaged.
    @Test func aSuccessfulRetryResetsTheFailedReads() throws {
        let copies = try twoCopies()
        let harness = Harness()
        harness.hint = .present(RouterKey(["cccc"]))
        let identity = makeController(copies.store, harness)
        _ = identity.resolveID(group: home, defaultID: copies.homeL)
        let question = try #require(identity.question)
        try setReadable(copies.file, false)
        defer { try? setReadable(copies.file, true) }
        identity.answer(.newNetwork, to: question)
        #expect(identity.saveFailed)
        try setReadable(copies.file, true)
        identity.retrySave()
        #expect(!identity.saveFailed)
        let id = identity.resolveID(group: home, defaultID: copies.homeL)
        #expect(identity.heldNetworkIDs.isEmpty)

        try setReadable(copies.file, false)
        #expect(!identity.authorizes(id))
        #expect(!identity.isDamaged, "failure, success, failure is not two in a row")
    }

    /// Item 2, match-stamp path: a refused stamp, a successful one, then a failed commit read: not damaged.
    @Test func aSuccessfulStampResetsTheFailedReads() throws {
        let copies = try twoCopies()
        let harness = Harness()
        harness.hint = .present(keyA)
        let identity = makeController(copies.store, harness)
        #expect(identity.resolveID(group: home, defaultID: copies.homeL) == copies.homeL)
        harness.now += 2 * 3600
        try setReadable(copies.file, false)
        defer { try? setReadable(copies.file, true) }
        _ = identity.resolveID(group: home, defaultID: copies.homeL)
        #expect(identity.heldNetworkIDs.contains(copies.homeL))
        try setReadable(copies.file, true)
        harness.now += 2 * 3600
        #expect(identity.resolveID(group: home, defaultID: copies.homeL) == copies.homeL)
        #expect(identity.heldNetworkIDs.isEmpty)

        try setReadable(copies.file, false)
        #expect(!identity.authorizes(copies.homeL))
        #expect(!identity.isDamaged, "failure, success, failure is not two in a row")
    }

    /// Item 3: one unreadable moment seen at commit and again by the detection it asks for at once is
    /// one failure: held and retried. Still unreadable at the scheduled retry: damaged.
    @Test func oneUnreadableMomentCountsOnce() throws {
        let copies = try twoCopies()
        let harness = Harness()
        harness.hint = .present(keyA)
        let identity = makeController(copies.store, harness, retryDelay: .seconds(2))
        #expect(identity.resolveID(group: home, defaultID: copies.homeL) == copies.homeL)
        harness.now += 2 * 3600
        try setReadable(copies.file, false)
        defer { try? setReadable(copies.file, true) }

        #expect(!identity.authorizes(copies.homeL))
        _ = identity.resolveID(group: home, defaultID: copies.homeL)
        #expect(identity.heldNetworkIDs.contains(copies.homeL))
        #expect(!identity.isDamaged, "the same blip, seen twice")

        harness.now += 2
        _ = identity.resolveID(group: home, defaultID: copies.homeL)
        #expect(identity.isDamaged, "still unreadable at the scheduled retry")
    }

    /// Item 4: a match stamp refused because the file is now a newer build's (`Paused`) never publishes
    /// the cached identification.
    @Test func aPausedMatchStampNeverPublishes() throws {
        let copies = try twoCopies()
        let harness = Harness()
        harness.hint = .present(keyA)
        let identity = makeController(copies.store, harness)
        #expect(identity.resolveID(group: home, defaultID: copies.homeL) == copies.homeL)
        harness.now += 2 * 3600
        try Data(#"{"schemaVersion": 99, "revision": 50}"#.utf8).write(to: copies.file)

        _ = identity.resolveID(group: home, defaultID: copies.homeL)

        #expect(identity.heldNetworkIDs.contains(copies.homeL))
        #expect(!identity.authorizes(copies.homeL))
    }
}
