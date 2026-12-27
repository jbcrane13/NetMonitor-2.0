import Foundation
import Testing
@testable import NetMonitorCore

/// Saves that go wrong after the new bundle is built (#930), in ways the real file system can't be made to on cue.
struct ProjectSaveFailureTests {
    private let folder: URL
    private let survey: URL
    private let files = StagedFileManager()
    private var manager = ProjectSaveLoadManager()

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProjectSaveFailureTests-\(UUID().uuidString)")
        survey = folder.appendingPathComponent("survey.netmonsurvey")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        manager.fileManager = files
    }

    @Test("the old survey is never deleted when it can't be moved back")
    func failedMoveBackKeepsTheOldSurveyAside() throws {
        defer { cleanUp() }
        try ProjectSaveLoadManager().save(project: project("Old"), to: survey)
        files.swap = { original, scratch in
            let aside = scratch.appendingPathComponent("aside.netmonsurvey")
            try FileManager.default.moveItem(at: original, to: aside)
            try Data("someone else's".utf8).write(to: original)
            return aside
        }

        #expect(throws: SurveyFileError.self) { try manager.save(project: project("New"), to: survey) }

        let aside = try #require(files.scratch).appendingPathComponent("aside.netmonsurvey")
        #expect(try manager.load(from: aside).name == "Old")
        #expect(try Data(contentsOf: survey) == Data("someone else's".utf8))
    }

    @Test("the old survey is moved back when the swap fails after moving it, and the new one stays aside")
    func failedSwapMovesTheOldSurveyBack() throws {
        defer { cleanUp() }
        try ProjectSaveLoadManager().save(project: project("Old"), to: survey)
        files.swap = { original, scratch in
            let aside = scratch.appendingPathComponent("aside.netmonsurvey")
            try FileManager.default.moveItem(at: original, to: aside)
            return aside
        }

        #expect(throws: SurveyFileError.self) { try manager.save(project: project("New"), to: survey) }

        #expect(try manager.load(from: survey).name == "Old")
        let draft = try #require(files.scratch).appendingPathComponent("survey.netmonsurvey")
        #expect(try manager.load(from: draft).name == "New")
    }

    /// A real failure: the survey's folder is read-only, so the system can't put anything in it.
    @Test("a bundle that can't be replaced keeps the old survey, and the new one aside")
    func failedReplaceKeepsTheOldSurvey() throws {
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            cleanUp()
        }
        let old = project("Old")
        try ProjectSaveLoadManager().save(project: old, to: survey)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)

        #expect(throws: SurveyFileError.self) { try manager.save(project: project("New"), to: survey) }

        let loaded = try manager.load(from: survey)
        #expect(loaded.name == "Old")
        #expect(loaded.measurementPoints.map(\.id) == old.measurementPoints.map(\.id))
        let draft = try #require(files.scratch).appendingPathComponent("survey.netmonsurvey")
        #expect(try manager.load(from: draft).name == "New")
    }

    @Test("the old survey is kept when the system moved it without saying where")
    func unreportedMoveKeepsTheOldSurveyAside() throws {
        defer { cleanUp() }
        try ProjectSaveLoadManager().save(project: project("Old"), to: survey)
        files.swap = { original, scratch in
            try FileManager.default.moveItem(at: original, to: scratch.appendingPathComponent("aside.netmonsurvey"))
            try ProjectSaveLoadManager().save(project: project("Someone else's"), to: original)
            return nil
        }

        #expect(throws: SurveyFileError.self) { try manager.save(project: project("New"), to: survey) }

        let kept = try #require(files.scratch)
        #expect(try manager.load(from: kept.appendingPathComponent("aside.netmonsurvey")).name == "Old")
        #expect(try manager.load(from: kept.appendingPathComponent("survey.netmonsurvey")).name == "New")
        #expect(try manager.load(from: survey).name == "Someone else's")
    }

    /// No check of what's at the path can prove the old survey is safe: another disk, reached through a link
    /// that changed, can use the same file number. So a failed replacement never deletes the folder.
    @Test("the old survey is kept when what's at its path only looks like it", arguments: [
        (isOnAnotherVolume: true, isReported: false), (isOnAnotherVolume: false, isReported: true)
    ])
    func lookalikeKeepsTheOldSurveyAside(isOnAnotherVolume: Bool, isReported: Bool) throws {
        defer { cleanUp() }
        try ProjectSaveLoadManager().save(project: project("Old"), to: survey)
        files.swap = { [files] original, scratch in
            var lookalike = try FileManager.default.attributesOfItem(atPath: original.path)
            if isOnAnotherVolume { lookalike[.systemNumber] = try #require(lookalike[.systemNumber] as? UInt64) + 1 }
            let aside = scratch.appendingPathComponent("aside.netmonsurvey")
            try FileManager.default.moveItem(at: original, to: aside)
            try ProjectSaveLoadManager().save(project: project("Someone else's"), to: original)
            files.attributes = lookalike
            return isReported ? aside : nil
        }

        #expect(throws: SurveyFileError.self) { try manager.save(project: project("New"), to: survey) }

        let aside = try #require(files.scratch).appendingPathComponent("aside.netmonsurvey")
        #expect(try ProjectSaveLoadManager().load(from: aside).name == "Old")
    }

    @Test("a bundle that can't be written leaves nothing in the replacement folder")
    func failedWriteLeavesNoDraft() throws {
        defer { cleanUp() }
        try ProjectSaveLoadManager().save(project: project("Old"), to: survey)
        // The floor plan is written first; then this point can't be encoded, as JSON has no NaN.
        var broken = project("New")
        broken.measurementPoints.append(MeasurementPoint(floorPlanX: .nan, floorPlanY: 0.5, rssi: -50))

        #expect(throws: SurveyFileError.self) { try manager.save(project: broken, to: survey) }

        #expect(try manager.load(from: survey).name == "Old")
        #expect(try !FileManager.default.fileExists(atPath: #require(files.scratch).path))
    }

    @Test("a folder that can't be made is reported as a failed save, in the system's words")
    func missingFolderThatCannotBeMade() throws {
        defer { cleanUp() }
        let blocked = folder.appendingPathComponent("blocked") // A file, where the folder should go.
        try Data().write(to: blocked)
        let reason = try #require(throws: (any Error).self) {
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        }.localizedDescription

        #expect(throws: SurveyFileError.writeFailed("Could not create bundle directory: \(reason)")) {
            try manager.save(project: project("New"), to: blocked.appendingPathComponent("survey.netmonsurvey"))
        }
    }

    @Test("a replacement folder that can't be made is reported as a failed save, and the old survey stays")
    func noReplacementFolder() throws {
        defer { cleanUp() }
        try ProjectSaveLoadManager().save(project: project("Old"), to: survey)
        let refused = CocoaError(.fileWriteNoPermission)
        files.whileStaging = { throw refused }

        #expect(throws: SurveyFileError.writeFailed("Could not create bundle directory: \(refused.localizedDescription)")) {
            try manager.save(project: project("New"), to: survey)
        }

        #expect(try manager.load(from: survey).name == "Old")
    }

    #if os(macOS)
    /// A shared disk can refuse everything outside the survey's own folder. The system then makes the
    /// replacement folder beside what it was asked about, so that has to be the survey, not its folder.
    @Test("a survey can be saved, and saved again, on a disk whose top folder is locked")
    func lockedTopFolder() throws {
        let disk = TestDisk(folder: folder)
        defer {
            if disk.detach() { cleanUp() } else { Issue.record("The test disk may still be attached, so its folder stays: \(disk.image.path)") }
        }
        guard disk.mount() else { try Test.cancel("hdiutil can't mount a test disk image here") }
        let surveys = disk.root.appendingPathComponent("Surveys")
        try FileManager.default.createDirectory(at: surveys, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: disk.root.path)

        let survey = surveys.appendingPathComponent("survey.netmonsurvey")
        for name in ["First", "Second"] {
            try manager.save(project: project(name), to: survey)
            #expect(try manager.load(from: survey).name == name)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: surveys.path) == ["survey.netmonsurvey"])
    }
    #endif

    @Test("a first save doesn't overwrite a survey that appeared meanwhile")
    func firstSaveKeepsASurveyThatAppeared() throws {
        defer { cleanUp() }
        files.whileStaging = { [survey] in try ProjectSaveLoadManager().save(project: project("Appeared"), to: survey) }

        #expect(throws: SurveyFileError.self) { try manager.save(project: project("New"), to: survey) }

        #expect(try manager.load(from: survey).name == "Appeared")
        #expect(try !FileManager.default.fileExists(atPath: #require(files.scratch).path))
    }

    @Test("a save that works leaves nothing in the replacement folder")
    func goodSavesCleanUp() throws {
        defer { cleanUp() }
        for name in ["First", "Second"] {
            try manager.save(project: project(name), to: survey)
            #expect(try manager.load(from: survey).name == name)
            #expect(try !FileManager.default.fileExists(atPath: #require(files.scratch).path))
        }
    }

    private func cleanUp() {
        for leftover in [folder, files.scratch].compactMap(\.self) { try? FileManager.default.removeItem(at: leftover) }
    }
}

#if os(macOS)
/// A small disk image for one test, which Finder doesn't show.
private final class TestDisk {
    let folder: URL
    /// Whether an hdiutil outlived SIGKILL. It may still attach the image.
    private var couldNotStop = false
    var image: URL { folder.appendingPathComponent("disk.dmg") }
    var root: URL { folder.appendingPathComponent("disk") }
    private let tool = URL(fileURLWithPath: "/usr/bin/hdiutil")

    init(folder: URL) { self.folder = folder }

    func mount() -> Bool {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return hdiutil("create", "-size", "10m", "-fs", "APFS", "-volname", "SurveySaveTest", image.path) != nil
            && hdiutil("attach", "-nobrowse", "-mountpoint", root.path, image.path) != nil
    }

    /// Tries for 30 seconds. True only once the system hasn't listed the image five times in a row, or if hdiutil
    /// doesn't exist.
    func detach() -> Bool {
        guard FileManager.default.isExecutableFile(atPath: tool.path) else { return true }
        try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: root.path)
        let end = ContinuousClock.now + .seconds(30)
        var timesGone = 0
        repeat {
            let attached = attachedImages()
            let mine = attached?.first(where: isMine)
            if attached != nil, mine == nil {
                timesGone += 1
                if timesGone == 5 {
                    return !couldNotStop
                }
            } else {
                // Without a list it still tries, by the mount point, even once the time is up.
                timesGone = 0
                let devices = (mine?["system-entities"] as? [[String: Any]])?.compactMap { $0["dev-entry"] as? String }
                _ = hdiutil("detach", "-force", devices?.first ?? root.path)
            }
            Thread.sleep(forTimeInterval: 0.1)
        } while ContinuousClock.now < end
        return false
    }

    /// The folder's name is unique. The rest of the path can be spelled two ways, with and without /private.
    private func isMine(_ attached: [String: Any]) -> Bool {
        (attached["image-path"] as? String)?.hasSuffix("/\(folder.lastPathComponent)/\(image.lastPathComponent)") == true
    }

    /// Nil when hdiutil didn't answer.
    private func attachedImages() -> [[String: Any]]? {
        guard let output = hdiutil("info", "-plist"),
              let info = try? PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any]
        else { return nil }
        return info["images"] as? [[String: Any]]
    }

    /// What hdiutil printed, or nil if it failed or took longer than 30 seconds. It has ended by then: asked to stop,
    /// it can still finish an attach, which a check made too early would miss.
    private func hdiutil(_ arguments: String...) -> Data? {
        let output = folder.appendingPathComponent("hdiutil-output")
        guard FileManager.default.createFile(atPath: output.path, contents: nil), let handle = try? FileHandle(forWritingTo: output)
        else { return nil }
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        if ends(process, within: 30) {
            return process.terminationStatus == 0 ? try? Data(contentsOf: output) : nil
        }
        process.terminate()
        if !ends(process, within: 10) {
            kill(process.processIdentifier, SIGKILL)
            couldNotStop = !ends(process, within: 10) || couldNotStop
        }
        return nil
    }

    private func ends(_ process: Process, within seconds: Int) -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while process.isRunning, ContinuousClock.now < end { Thread.sleep(forTimeInterval: 0.01) }
        return !process.isRunning
    }
}
#endif

private func project(_ name: String) -> SurveyProject {
    let plan = FloorPlan(imageData: Data([1, 2, 3]), widthMeters: 1, heightMeters: 1, pixelWidth: 1, pixelHeight: 1)
    return SurveyProject(name: name, floorPlan: plan, measurementPoints: [MeasurementPoint(floorPlanX: 0.5, floorPlanY: 0.5, rssi: -50)])
}

/// The real file manager, except where a test steps in. Each test has its own and uses it on one thread.
private final class StagedFileManager: FileManager, @unchecked Sendable {
    /// The last replacement folder a save asked for.
    private(set) var scratch: URL?
    /// Runs once a save has looked at the destination and is about to build its bundle.
    var whileStaging: () throws -> Void = {}
    /// Fails the swap after doing this: it returns where it left the original, or nil to not say.
    var swap: ((_ original: URL, _ scratch: URL) throws -> URL?)?

    /// What every path is said to have, once set. Saves read no attributes now. This stays so that the look-alike
    /// tests fail if a check of the file number ever decides again whether to delete the folder.
    var attributes: [FileAttributeKey: Any]?

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        try attributes ?? super.attributesOfItem(atPath: path)
    }

    override func url(
        for directory: SearchPathDirectory, in domain: SearchPathDomainMask, appropriateFor url: URL?, create shouldCreate: Bool
    ) throws -> URL {
        let folder = try super.url(for: directory, in: domain, appropriateFor: url, create: shouldCreate)
        scratch = folder
        try whileStaging()
        return folder
    }

    override func replaceItem(
        at originalItemURL: URL, withItemAt newItemURL: URL, backupItemName: String?, options: ItemReplacementOptions = [],
        resultingItemURL resultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?
    ) throws {
        guard let swap, let scratch else {
            return try super.replaceItem(
                at: originalItemURL, withItemAt: newItemURL, backupItemName: backupItemName, options: options, resultingItemURL: resultingURL
            )
        }
        let aside = try swap(originalItemURL, scratch)
        throw CocoaError(.fileWriteUnknown, userInfo: aside.map { ["NSFileOriginalItemLocationKey": $0] } ?? [:])
    }
}
