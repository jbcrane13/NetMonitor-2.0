import Foundation
import Testing
@testable import NetMonitorCore

/// #648 (with #646's scenario): a locked update's freshness check fails closed. When the identity
/// file can't be read, this copy can't know whether another copy changed it, so it never writes its
/// cached contents over the file.
extension NetworkIdentityControllerTests {
    struct TwoCopies {
        let store: NetworkIdentityStore
        let other: NetworkIdentityStore
        let homeL: UUID
        let siteN: UUID
        let file: URL
    }

    /// L holds keyA and N holds keyB, in one store, with a second copy of it opened afterwards.
    private func twoCopies() throws -> TwoCopies {
        let (store, dir, defaults) = try makeStore()
        let homeL = UUID()
        let siteN = UUID()
        try store.update { contents in
            contents.records += [
                IdentityRecord(id: homeL, group: home, recordClass: .bound), IdentityRecord(id: siteN, group: home, recordClass: .bound)
            ]
            contents.approvals += [
                IdentityApproval(group: home, key: keyA, recordID: homeL), IdentityApproval(group: home, key: keyB, recordID: siteN)
            ]
        }
        let other = NetworkIdentityStore(directory: dir, defaults: defaults, legacyNetworks: { [:] }, reservedIDs: { [] })
        return TwoCopies(store: store, other: other, homeL: homeL, siteN: siteN, file: dir.appending(path: NetworkIdentityStore.fileName))
    }

    private func moveKeyA(to id: UUID) -> (inout NetworkIdentityStore.Contents) -> Void {
        { contents in NetworkIdentityController.approve(self.keyA, group: self.home, on: id, now: Date(), in: &contents) }
    }

    private func setReadable(_ file: URL, _ readable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: readable ? 0o644 : 0o000], ofItemAtPath: file.path)
    }

    /// #648: both copies at revision R; A has a question open; B moves an approval (R+1); the file
    /// becomes unreadable (its directory stays writable); A's answer is refused, B's file is untouched
    /// and A stays held. Once reads recover, the retried answer conflicts rather than replaying over B.
    @Test func anAnswerNeverOverwritesAnUnreadableFile() throws {
        let copies = try twoCopies()
        let harness = Harness()
        harness.hint = .present(RouterKey(["cccc"]))
        let identity = makeController(copies.store, harness)
        _ = identity.resolveID(group: home, defaultID: copies.homeL)
        let question = try #require(identity.question)
        try copies.other.update(moveKeyA(to: copies.siteN))
        let written = try Data(contentsOf: copies.file)
        try setReadable(copies.file, false)
        defer { try? setReadable(copies.file, true) }

        identity.answer(.newNetwork, to: question)

        #expect(identity.saveFailed)
        #expect(identity.question == question, "still held, the question kept")
        #expect(copies.store.contents.revision == copies.other.contents.revision - 1, "nothing written from this copy")
        try setReadable(copies.file, true)
        #expect(try Data(contentsOf: copies.file) == written, "the other copy's file is untouched")

        identity.retrySave()
        #expect(copies.store.contents == copies.other.contents, "the retry reloaded the other copy's revision")
        #expect(try Data(contentsOf: copies.file) == written)
    }

    /// #646's scenario: A identified L and its match stamp is over an hour old; B moves keyA to N; reads
    /// fail during authorization and the following update. Nothing commits under L and L is never
    /// rewritten; when reads recover, A loads N.
    @Test func anExpiredMatchStampNeverOverwritesAnUnreadableFile() throws {
        let copies = try twoCopies()
        let harness = Harness()
        harness.hint = .present(keyA)
        let identity = makeController(copies.store, harness)
        #expect(identity.resolveID(group: home, defaultID: copies.homeL) == copies.homeL)
        #expect(identity.authorizes(copies.homeL))
        // The second copy is stale (this copy stamped the match): a conflict reloads it, then it writes.
        do { try copies.other.update(moveKeyA(to: copies.siteN)) } catch is NetworkIdentityStore.Conflict {
            try copies.other.update(moveKeyA(to: copies.siteN))
        }
        let written = try Data(contentsOf: copies.file)
        harness.now += 2 * 3600
        try setReadable(copies.file, false)
        defer { try? setReadable(copies.file, true) }

        #expect(!identity.authorizes(copies.homeL))
        _ = identity.resolveID(group: home, defaultID: copies.homeL)
        #expect(identity.heldNetworkIDs.contains(copies.homeL), "a refused match stamp never publishes the cached identification")
        #expect(!identity.authorizes(copies.homeL))
        try setReadable(copies.file, true)
        #expect(try Data(contentsOf: copies.file) == written, "L was never rewritten")

        // Two failed reads in a row: the damaged state, as at commit (round 8). Starting over loads the
        // other copy's valid file rather than rebuilding over it.
        #expect(identity.isDamaged)
        identity.startOver()
        #expect(identity.resolveID(group: home, defaultID: copies.homeL) == copies.siteN)
        #expect(identity.authorizes(copies.siteN))
        #expect(!identity.authorizes(copies.homeL))
        #expect(copies.store.contents.approvals.first { $0.key == keyA }?.recordID == copies.siteN)
    }

    /// One refused match stamp alone holds without damage; once reads recover, the next detection
    /// reloads the other copy's file (a conflict) and resolves N, with no Start over and L never rewritten.
    @Test func oneRefusedMatchStampHoldsThenRecoversToTheOtherCopysNetwork() throws {
        let copies = try twoCopies()
        let harness = Harness()
        harness.hint = .present(keyA)
        let identity = makeController(copies.store, harness)
        #expect(identity.resolveID(group: home, defaultID: copies.homeL) == copies.homeL)
        do { try copies.other.update(moveKeyA(to: copies.siteN)) } catch is NetworkIdentityStore.Conflict {
            try copies.other.update(moveKeyA(to: copies.siteN))
        }
        let written = try Data(contentsOf: copies.file)
        harness.now += 2 * 3600
        try setReadable(copies.file, false)
        defer { try? setReadable(copies.file, true) }

        _ = identity.resolveID(group: home, defaultID: copies.homeL)
        #expect(identity.heldNetworkIDs.contains(copies.homeL))
        #expect(!identity.authorizes(copies.homeL))
        #expect(!identity.isDamaged)
        try setReadable(copies.file, true)

        #expect(identity.resolveID(group: home, defaultID: copies.homeL) == copies.siteN)
        #expect(identity.authorizes(copies.siteN))
        #expect(!identity.isDamaged)
        #expect(try Data(contentsOf: copies.file) == written, "L was never rewritten")
    }
}
