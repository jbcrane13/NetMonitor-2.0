import Foundation
import Testing
@testable import NetMonitorCore

/// #648 review round 2: a file that stays unreadable still has a way out, and no recovery deletes it.
/// Start over first repairs the file's owner read permission and adopts it; failing that, it refuses,
/// and only on an attempt at least 30 s after the first refusal sets the file aside and rebuilds.
extension NetworkIdentityControllerTests {
    final class Clock {
        var now = Date(timeIntervalSince1970: 2_000_000)
    }

    /// L (keyA) and N (keyB) in one file, two copies of the store on it sharing one clock.
    private func copies(_ clock: Clock) throws -> (store: NetworkIdentityStore, other: NetworkIdentityStore, ids: [UUID], dir: URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "identity-\(UUID().uuidString)", directoryHint: .isDirectory)
        let defaults = try #require(UserDefaults(suiteName: "identity-\(UUID().uuidString)"))
        func open() -> NetworkIdentityStore {
            NetworkIdentityStore(directory: dir, defaults: defaults, legacyNetworks: { [:] }, reservedIDs: { [] }, now: { clock.now })
        }
        let store = open()
        let ids = [UUID(), UUID()]
        try store.update { contents in
            contents.records += ids.map { IdentityRecord(id: $0, group: home, recordClass: .bound) }
            contents.approvals += [
                IdentityApproval(group: home, key: keyA, recordID: ids[0]), IdentityApproval(group: home, key: keyB, recordID: ids[1])
            ]
        }
        return (store, open(), ids, dir)
    }

    /// Repair first: permissions 000 and no outside fix. Start over restores the owner's read
    /// permission and adopts the other copy's revision; nothing is overwritten.
    @Test func startOverRepairsTheOwnersReadPermissionAndAdoptsTheFile() throws {
        let clock = Clock()
        let setup = try copies(clock)
        let file = setup.dir.appending(path: NetworkIdentityStore.fileName)
        try setup.other.update(moveKeyA(to: setup.ids[1]))
        let written = try Data(contentsOf: file)
        try setReadable(file, false)
        defer { try? setReadable(file, true) }
        setup.store.pauseAsDamaged()

        try setup.store.startOver()

        #expect(setup.store.state == .ready)
        #expect(setup.store.contents == setup.other.contents)
        #expect(try Data(contentsOf: file) == written, "nothing overwritten")
    }

    /// Then set aside, never delete: a file that can't be read or repaired (a directory in its place).
    /// The first Start over refuses, a second within 30 s refuses, one after 30 s moves it aside under a
    /// quarantine name and rebuilds with every known network; the other copy then reloads, never writes
    /// its cache over the rebuilt file.
    @Test func startOverSetsAnUnrepairableFileAsideOnlyAfterTheWait() throws {
        let clock = Clock()
        let setup = try copies(clock)
        let file = setup.dir.appending(path: NetworkIdentityStore.fileName)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: file.appending(path: "marker"))
        setup.store.pauseAsDamaged()

        #expect(throws: NetworkIdentityStore.Unreadable.self) { try setup.store.startOver() }
        clock.now += 10
        #expect(throws: NetworkIdentityStore.Unreadable.self) { try setup.store.startOver() }
        #expect(setup.store.state == .damaged)
        clock.now += 25

        try setup.store.startOver()

        #expect(setup.store.state == .ready)
        #expect(Set(setup.store.contents.records.map(\.id)).isSuperset(of: setup.ids), "every known network offered")
        let names = try FileManager.default.contentsOfDirectory(atPath: setup.dir.path)
        let aside = try #require(names.first { $0.hasPrefix("\(NetworkIdentityStore.fileName).damaged-") })
        #expect(try Data(contentsOf: setup.dir.appending(path: aside).appending(path: "marker")) == Data("kept".utf8))
        #expect(try Data(contentsOf: file).isEmpty == false)

        let rebuilt = try Data(contentsOf: file)
        #expect(throws: NetworkIdentityStore.Conflict.self) {
            try setup.other.update { $0.records.append(IdentityRecord(id: UUID(), group: self.home, recordClass: .bucket)) }
        }
        #expect(setup.other.contents == setup.store.contents, "the other copy reloaded the rebuilt file")
        #expect(try Data(contentsOf: file) == rebuilt)
    }

    /// Through the controller: the refused attempt asks to try again; the one after the wait clears the
    /// damaged state and raises the rebuilt notice until it's acknowledged.
    @Test func theControllerReportsTheSetAsideRebuild() throws {
        let clock = Clock()
        let setup = try copies(clock)
        let file = setup.dir.appending(path: NetworkIdentityStore.fileName)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        setup.store.pauseAsDamaged()
        let identity = makeController(setup.store, Harness())

        identity.startOver()
        #expect(identity.isDamaged)
        #expect(identity.startOverUnreadable)
        #expect(!identity.rebuiltAfterSettingAside)
        clock.now += NetworkIdentityStore.setAsideWait
        identity.startOver()
        #expect(!identity.isDamaged)
        #expect(!identity.startOverUnreadable)
        #expect(identity.rebuiltAfterSettingAside)
        identity.acknowledgeRebuild()
        #expect(!identity.rebuiltAfterSettingAside)
    }
}
