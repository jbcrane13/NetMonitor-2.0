import Foundation
import Testing
@testable import NetMonitorCore

/// #695: two rare two-copy orderings in the set-aside recovery (#670, Codex post-merge review).
/// Nothing is set aside or rebuilt over while another copy's valid file is in place, and a rebuild is
/// news to every other copy even when it reuses a revision one of them cached.
extension NetworkIdentityControllerTests {
    final class OrderingClock {
        var now = Date(timeIntervalSince1970: 2_000_000)
    }

    /// One directory and defaults suite, as two copies of the app share them, and a way to open a copy.
    private func shared(_ clock: OrderingClock) throws -> (open: () -> NetworkIdentityStore, defaults: UserDefaults, dir: URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "identity-\(UUID().uuidString)", directoryHint: .isDirectory)
        let defaults = try #require(UserDefaults(suiteName: "identity-\(UUID().uuidString)"))
        let open = {
            NetworkIdentityStore(directory: dir, defaults: defaults, legacyNetworks: { [:] }, reservedIDs: { [] }, now: { clock.now })
        }
        return (open, defaults, dir)
    }

    /// Ordering 1: copy A writes revision R+1 and stops before recording it in the shared defaults;
    /// copy B reads and caches R+1. The file later can't be read or repaired, and a relaunched A sets it
    /// aside and rebuilds, at R+1 again from the defaults. B must see the rebuild as a change.
    private func rebuildAtACachedRevision() throws -> (rebuilt: NetworkIdentityStore, other: NetworkIdentityStore, file: URL) {
        let clock = OrderingClock()
        let setup = try shared(clock)
        let file = setup.dir.appending(path: NetworkIdentityStore.fileName)
        let first = setup.open()
        let ids = [UUID(), UUID()]
        try first.update { contents in
            contents.records += ids.map { IdentityRecord(id: $0, group: home, recordClass: .bound) }
            contents.approvals += [
                IdentityApproval(group: home, key: keyA, recordID: ids[0]), IdentityApproval(group: home, key: keyB, recordID: ids[1])
            ]
        }
        let other = setup.open()
        let recorded = setup.defaults.integer(forKey: NetworkIdentityStore.revisionKey)
        try first.update(moveKeyA(to: ids[1]))
        setup.defaults.set(recorded, forKey: NetworkIdentityStore.revisionKey)
        #expect(other.reloadIfChangedOnDisk() == .changed)

        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let relaunched = setup.open()
        #expect(relaunched.state == .damaged)
        #expect(throws: NetworkIdentityStore.Unreadable.self) { try relaunched.startOver() }
        clock.now += NetworkIdentityStore.setAsideWait
        #expect(try relaunched.startOver() == .setAside)
        #expect(relaunched.contents.revision == other.contents.revision, "the rebuild reuses the revision the other copy cached")
        return (relaunched, other, file)
    }

    @Test func aRebuildAtACachedRevisionIsAChangeToTheOtherCopy() throws {
        let setup = try rebuildAtACachedRevision()

        #expect(setup.other.reloadIfChangedOnDisk() == .changed)
        #expect(setup.other.contents == setup.rebuilt.contents, "the other copy dropped the removed approvals")
    }

    @Test func theOtherCopyNeverWritesItsCacheOverARebuildAtTheSameRevision() throws {
        let setup = try rebuildAtACachedRevision()
        let rebuilt = try Data(contentsOf: setup.file)

        #expect(throws: NetworkIdentityStore.Conflict.self) {
            try setup.other.update { $0.records.append(IdentityRecord(id: UUID(), group: self.home, recordClass: .bucket)) }
        }
        #expect(try Data(contentsOf: setup.file) == rebuilt)
        #expect(setup.other.contents == setup.rebuilt.contents)
    }

    #if os(macOS)
    /// Ordering 2: A's Start over is refused (unreadable file) at t=0. Reads recover and B replaces the
    /// file with valid newer approvals. Past the wait, A's Start over meets one transient read failure
    /// on B's file (owner read permission present, so nothing to repair): it must not set B's file
    /// aside on the old refusal, and once the file reads it adopts B's approvals.
    @Test func anOldRefusalNeverSetsAsideAnotherCopysReplacement() throws {
        let clock = OrderingClock()
        let setup = try shared(clock)
        let file = setup.dir.appending(path: NetworkIdentityStore.fileName)
        let damaged = setup.open()
        let other = setup.open()
        let ids = [UUID(), UUID()]
        try other.update { contents in
            contents.records += ids.map { IdentityRecord(id: $0, group: home, recordClass: .bound) }
            contents.approvals += [
                IdentityApproval(group: home, key: keyA, recordID: ids[0]), IdentityApproval(group: home, key: keyB, recordID: ids[1])
            ]
        }
        let valid = setup.dir.appending(path: "valid.json")
        try FileManager.default.moveItem(at: file, to: valid)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        damaged.pauseAsDamaged()
        #expect(throws: NetworkIdentityStore.Unreadable.self) { try damaged.startOver() }

        // Reads recover; B replaces the file (atomically: a new file) with newer approvals.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: valid, to: file)
        try other.update(moveKeyA(to: ids[1]))
        let replacement = try Data(contentsOf: file)

        clock.now += NetworkIdentityStore.setAsideWait + 10
        try denyRead(file, true)
        #expect(throws: NetworkIdentityStore.Unreadable.self) { try damaged.startOver() }
        try denyRead(file, false)

        #expect(try damaged.startOver() == .loaded)
        #expect(damaged.contents == other.contents)
        #expect(try Data(contentsOf: file) == replacement, "B's file was neither set aside nor rebuilt over")
        let names = try FileManager.default.contentsOfDirectory(atPath: setup.dir.path)
        #expect(!names.contains { $0.hasSuffix("-unreadable") })
    }

    /// A read failure the owner's read permission can't explain: an access-control entry denying reads.
    private func denyRead(_ file: URL, _ deny: Bool) throws {
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = [deny ? "+a" : "-a", "everyone deny read", file.path]
        try chmod.run()
        chmod.waitUntilExit()
        #expect(chmod.terminationStatus == 0)
    }
    #endif
}
