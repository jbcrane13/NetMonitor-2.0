import Foundation
import SwiftUI
import Testing
import UIKit
@testable import NetMonitor_iOS
import NetMonitorCore

/// A survey folder of its own under the temporary directory.
func throwawayHeatmapFolder() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("surveys-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func throwawayHeatmapFiles() -> HeatmapFileManager {
    HeatmapFileManager(directory: throwawayHeatmapFolder())
}

/// What is on disk after each thing a user does to a survey (#908).
@Suite("Heatmap survey autosave")
@MainActor
struct HeatmapSurveyAutosaveTests {
    private let folder = throwawayHeatmapFolder()
    private let service = MockHeatmapService()

    private var files: HeatmapFileManager { HeatmapFileManager(directory: folder) }

    private func viewModel() -> HeatmapSurveyViewModel {
        HeatmapSurveyViewModel(service: service, fileManager: files)
    }

    private func surveys() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".netmonsurvey") }
            .sorted()
    }

    private func pointsOnDisk(_ file: String) throws -> Int {
        try files.load(from: folder.appendingPathComponent(file)).measurementPoints.count
    }

    private func project(_ name: String, points: Int) -> SurveyProject {
        SurveyProject(
            name: name,
            floorPlan: FloorPlan(imageData: Data([1]), widthMeters: 10, heightMeters: 10, pixelWidth: 100, pixelHeight: 100),
            measurementPoints: (0 ..< points).map { MeasurementPoint(floorPlanX: Double($0) / 10, floorPlanY: 0.5, rssi: -50) }
        )
    }

    /// Writes a survey and returns where it is.
    private func stored(_ name: String, points: Int, at path: String) throws -> URL {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.save(project: project(name, points: points), to: url)
        return url
    }

    private func measure(_ vm: HeatmapSurveyViewModel) async {
        await vm.takeMeasurement(at: CGPoint(x: 0.5, y: 0.5))
    }

    /// True once a held measurement signals that it started, false after 5 s.
    private func started(_ stream: AsyncStream<Void>, _ signal: AsyncStream<Void>.Continuation) async -> Bool {
        let limit = Task {
            try? await Task.sleep(for: .seconds(5))
            signal.finish()
        }
        defer { limit.cancel() }
        for await _ in stream {
            return true
        }
        return false
    }

    private var photo: Data {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
    }

    @Test func oneNewPointIsOnDisk() async throws {
        let vm = viewModel()
        try vm.importFloorPlan(imageData: photo, name: "Flat")

        await measure(vm)

        #expect(try pointsOnDisk("Flat.netmonsurvey") == 1)
    }

    @Test func deleteUndoAndClearAreWhatIsOnDisk() throws {
        let vm = viewModel()
        try vm.loadProject(from: stored("Flat", points: 3, at: "Flat.netmonsurvey"))

        vm.deleteMeasurement(id: vm.measurementPoints[0].id)
        #expect(try pointsOnDisk("Flat.netmonsurvey") == 2)
        vm.clearMeasurements()
        #expect(try pointsOnDisk("Flat.netmonsurvey") == 0)
        vm.undo()
        #expect(try pointsOnDisk("Flat.netmonsurvey") == 2)
    }

    @Test func aNewSurveyShowsNoSavedTick() async throws {
        let vm = viewModel()
        try vm.importFloorPlan(imageData: photo, name: "Flat")
        await measure(vm)
        #expect(vm.lastSaveDate != nil)

        try vm.importFloorPlan(imageData: photo, name: "Attic")
        vm.skipCalibration()

        #expect(vm.lastSaveDate == nil)
    }

    @Test func anImportAloneWritesNothing() throws {
        try viewModel().importFloorPlan(imageData: photo, name: "Flat")

        #expect(surveys().isEmpty)
    }

    @Test func anAppliedCalibrationAloneIsOnDisk() throws {
        let vm = viewModel()
        try vm.importFloorPlan(imageData: photo, name: "Flat")
        vm.addCalibrationPoint(at: .zero)
        vm.addCalibrationPoint(at: CGPoint(x: 1, y: 0))

        vm.completeCalibration(distance: 4, isFeet: false)

        let saved = try files.load(from: folder.appendingPathComponent("Flat.netmonsurvey"))
        #expect(saved.floorPlan.calibrationPoints?.count == 2)
        #expect(abs(saved.floorPlan.widthMeters - 4) < 0.001, "the plan's width is the 4 m typed in (#1287)")
    }

    @Test func anImportAndASkippedCalibrationWriteNothing() throws {
        let vm = viewModel()
        try vm.importFloorPlan(imageData: photo, name: "Flat")

        vm.skipCalibration()

        #expect(surveys().isEmpty)
    }

    @Test func theFirstPointAfterASkipIsOnDisk() async throws {
        let vm = viewModel()
        try vm.importFloorPlan(imageData: photo, name: "Flat")
        vm.skipCalibration()

        await measure(vm)

        #expect(try pointsOnDisk("Flat.netmonsurvey") == 1)
    }

    @Test func twoPhotoImportsKeepTwoFiles() async throws {
        for _ in 0 ..< 2 {
            let vm = viewModel()
            try vm.importFloorPlan(imageData: photo, name: "Photo Import")
            await measure(vm)
        }

        #expect(surveys() == ["Photo Import 2.netmonsurvey", "Photo Import.netmonsurvey"])
    }

    /// Saved by an older build, or renamed in Files: the file name and the survey name differ.
    @Test func aSurveyOpenedFromTheListSavesBackToItsOwnFile() async throws {
        let vm = viewModel()
        try vm.loadProject(from: stored("Flat", points: 1, at: "Old name.netmonsurvey"))

        await measure(vm)
        vm.autoSave()

        #expect(surveys() == ["Old name.netmonsurvey"])
        #expect(try pointsOnDisk("Old name.netmonsurvey") == 2)
    }

    /// AirDrop and Mail put files in Documents/Inbox, which the list doesn't show.
    @Test func aCopyOpenedFromElsewhereLeavesTheLocalSurveyAlone() async throws {
        _ = try stored("Flat", points: 1, at: "Flat.netmonsurvey")
        let vm = viewModel()
        try vm.loadProject(from: stored("Flat", points: 3, at: "Inbox/Flat.netmonsurvey"))

        await measure(vm)
        await measure(vm)

        #expect(surveys() == ["Flat 2.netmonsurvey", "Flat.netmonsurvey"])
        #expect(try pointsOnDisk("Flat.netmonsurvey") == 1)
        #expect(try pointsOnDisk("Flat 2.netmonsurvey") == 5)
        #expect(try pointsOnDisk("Inbox/Flat.netmonsurvey") == 3)
    }

    /// `/var` and `/private/var` are one place; a link stands in for that here.
    @Test func aPathThatResolvesIntoTheFolderCountsAsInIt() async throws {
        _ = try stored("Flat", points: 1, at: "Old name.netmonsurvey")
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let vm = viewModel()
        try vm.loadProject(from: link.appendingPathComponent("Old name.netmonsurvey"))

        await measure(vm)

        #expect(surveys() == ["Old name.netmonsurvey"])
        #expect(try pointsOnDisk("Old name.netmonsurvey") == 2)
    }

    @Test func aMeasurementThatEndsAfterAnotherSurveyWasOpenedIsDropped() async throws {
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let (began, begin) = AsyncStream<Void>.makeStream()
        service.beforeAnswer = {
            begin.yield()
            for await _ in hold {}
        }
        let other = try stored("Other", points: 0, at: "Other.netmonsurvey")
        let vm = viewModel()
        try vm.importFloorPlan(imageData: photo, name: "Flat")
        let measurement = Task { await measure(vm) }
        try #require(await started(began, begin))

        try vm.loadProject(from: other)
        release.finish()
        await measurement.value

        #expect(vm.measurementPoints.isEmpty)
        #expect(try pointsOnDisk("Other.netmonsurvey") == 0)
        #expect(surveys() == ["Other.netmonsurvey"])
    }

    /// Awaits the render itself, so a slow one can't pass the test by not having finished.
    @Test func aHeatmapThatFinishesAfterAnotherSurveyWasOpenedIsDropped() async throws {
        let drawn = try stored("Flat", points: 3, at: "Flat.netmonsurvey")
        let other = try stored("Other", points: 0, at: "Other.netmonsurvey")
        let vm = viewModel()
        try vm.loadProject(from: drawn)
        let render = try #require(vm.renderTask)
        try vm.loadProject(from: other)

        await render.value

        #expect(vm.heatmapImage == nil)
        #expect(!vm.isHeatmapGenerated)
    }

    /// A point JSON can't hold makes the write fail part way.
    @Test func aFailedWriteLeavesThePreviousSurvey() throws {
        let vm = viewModel()
        try vm.loadProject(from: stored("Flat", points: 2, at: "Flat.netmonsurvey"))
        vm.measurementPoints.append(MeasurementPoint(floorPlanX: .nan, floorPlanY: 0, rssi: -50))

        vm.autoSave()

        #expect(vm.errorMessage?.contains("Could not encode") == true)
        #expect(vm.lastSaveDate == nil)
        #expect(try pointsOnDisk("Flat.netmonsurvey") == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Flat.netmonsurvey"])
    }

    /// Only a taken name moves on to the next one; any other failure shows.
    @Test func aFirstSaveThatCannotBeWrittenSaysSo() async throws {
        let vm = viewModel()
        try vm.importFloorPlan(imageData: photo, name: "Flat")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        await measure(vm)

        #expect(vm.errorMessage != nil)
        #expect(surveys().isEmpty)
    }

    /// Renamed in Files and another survey put where it was.
    @Test(arguments: ["Other", "Flat"])
    func anotherSurveyPutAtThePathIsLeftAlone(name: String) async throws {
        let url = try stored("Flat", points: 1, at: "Flat.netmonsurvey")
        let vm = viewModel()
        try vm.loadProject(from: url)
        try FileManager.default.removeItem(at: url)
        _ = try stored(name, points: 3, at: "Flat.netmonsurvey")

        await measure(vm)
        await measure(vm)

        #expect(surveys() == ["Flat 2.netmonsurvey", "Flat.netmonsurvey"])
        #expect(try pointsOnDisk("Flat.netmonsurvey") == 3)
        #expect(try pointsOnDisk("Flat 2.netmonsurvey") == 3)
    }

    /// The floor plan is its own file in the bundle, and a save replaces it too.
    @Test func aFloorPlanChangedOnDiskIsLeftAlone() async throws {
        let url = try stored("Flat", points: 1, at: "Flat.netmonsurvey")
        let vm = viewModel()
        try vm.loadProject(from: url)
        try Data([9, 9]).write(to: url.appendingPathComponent("floorplan.png"))

        await measure(vm)

        #expect(surveys() == ["Flat 2.netmonsurvey", "Flat.netmonsurvey"])
        #expect(try files.load(from: url).floorPlan.imageData == Data([9, 9]))
    }

    @Test func somethingUnreadableAtThePathIsLeftAlone() async throws {
        let url = try stored("Flat", points: 1, at: "Flat.netmonsurvey")
        let vm = viewModel()
        try vm.loadProject(from: url)
        try FileManager.default.removeItem(at: url.appendingPathComponent("survey.json"))

        await measure(vm)

        #expect(surveys() == ["Flat 2.netmonsurvey", "Flat.netmonsurvey"])
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathComponent("survey.json").path))
    }

    @Test func aRenamedSurveyKeepsItsFileAndOursReturnsUnderTheOldName() async throws {
        let url = try stored("Flat", points: 1, at: "Old name.netmonsurvey")
        let vm = viewModel()
        try vm.loadProject(from: url)
        try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent("Kept.netmonsurvey"))

        await measure(vm)

        #expect(surveys() == ["Kept.netmonsurvey", "Old name.netmonsurvey"])
        #expect(try pointsOnDisk("Kept.netmonsurvey") == 1)
        #expect(try pointsOnDisk("Old name.netmonsurvey") == 2)
    }

    /// The first screen is left while it measures, and the survey is reopened and edited.
    @Test func aLateMeasurementFromALeftScreenKeepsBothVersions() async throws {
        let url = try stored("Flat", points: 2, at: "Flat.netmonsurvey")
        let (hold, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let slow = MockHeatmapService()
        let (began, begin) = AsyncStream<Void>.makeStream()
        slow.beforeAnswer = {
            begin.yield()
            for await _ in hold {}
        }
        let left = HeatmapSurveyViewModel(service: slow, fileManager: files)
        try left.loadProject(from: url)
        let measurement = Task { await measure(left) }
        try #require(await started(began, begin))
        let reopened = viewModel()
        try reopened.loadProject(from: url)
        reopened.deleteMeasurement(id: reopened.measurementPoints[0].id)

        release.finish()
        await measurement.value

        #expect(surveys() == ["Flat 2.netmonsurvey", "Flat.netmonsurvey"])
        #expect(try pointsOnDisk("Flat.netmonsurvey") == 1)
        #expect(try pointsOnDisk("Flat 2.netmonsurvey") == 3)
    }

    @Test func aClearAskedAboutOneSurveyLeavesTheNextAlone() throws {
        let other = try stored("Other", points: 2, at: "Other.netmonsurvey")
        let vm = viewModel()
        try vm.loadProject(from: stored("Flat", points: 3, at: "Flat.netmonsurvey"))
        let asked = vm.surveyNumber
        try vm.loadProject(from: other)

        vm.clearMeasurements(surveyNumber: asked)

        #expect(vm.measurementPoints.count == 2)
        vm.clearMeasurements(surveyNumber: vm.surveyNumber)
        #expect(vm.measurementPoints.isEmpty)
    }

    /// Room-scan names are free text.
    @Test func aNameWithASlashSavesListsAndShares() async throws {
        let vm = viewModel()
        try vm.importFloorPlan(imageData: photo, name: "Floor 1/2")

        await measure(vm)

        #expect(surveys() == ["Floor 1-2.netmonsurvey"])
        #expect(try pointsOnDisk("Floor 1-2.netmonsurvey") == 1)
        let shared = try #require(vm.exportProjectFile())
        #expect(try files.load(from: shared).measurementPoints.count == 1)
    }

    /// What a failed replace leaves behind, and whether the draft must survive it.
    enum FailedReplace: CaseIterable {
        case originalMovedAndRestored, originalMovedAndLost, originalMovedAndPathTaken
        case originalUntouched, originalGoneUnreported, originalChangedUnreported

        var keepsDraft: Bool { self != .originalMovedAndRestored && self != .originalUntouched }
    }

    /// Apple: a failed replace can leave the original somewhere else, named in the error.
    @Test(arguments: FailedReplace.allCases)
    func aFailedReplaceKeepsTheDraftUnlessTheOriginalIsSafe(outcome: FailedReplace) async throws {
        let url = try stored("Flat", points: 2, at: "Flat.netmonsurvey")
        let aside = throwawayHeatmapFolder().appendingPathComponent("original.netmonsurvey")
        var draft: URL?
        let failing = HeatmapFileManager(directory: folder) { original, finished in
            draft = finished
            var info: [String: Any] = [:]
            if outcome == .originalChangedUnreported {
                try Data([9]).write(to: original.appendingPathComponent("floorplan.png"))
            } else if outcome != .originalUntouched {
                try FileManager.default.moveItem(at: original, to: aside)
            }
            if outcome == .originalMovedAndPathTaken {
                try Data().write(to: original)
            }
            if [.originalMovedAndRestored, .originalMovedAndLost, .originalMovedAndPathTaken].contains(outcome) {
                info["NSFileOriginalItemLocationKey"] = outcome == .originalMovedAndLost ? aside.appendingPathExtension("gone") : aside
            }
            throw NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: info)
        }
        let vm = HeatmapSurveyViewModel(service: service, fileManager: failing)
        try vm.loadProject(from: url)

        await measure(vm)

        #expect(vm.errorMessage != nil)
        let staged = try #require(draft)
        #expect(FileManager.default.fileExists(atPath: staged.path) == outcome.keepsDraft)
        if !outcome.keepsDraft {
            #expect(try pointsOnDisk("Flat.netmonsurvey") == 2)
        }
        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
    }

    @Test func aHundredTakenNamesShowAnErrorInsteadOfTryingForEver() async throws {
        let taken = ["Flat"] + (2 ... 100).map { "Flat \($0)" }
        for name in taken {
            try Data().write(to: folder.appendingPathComponent("\(name).netmonsurvey"))
        }
        let vm = viewModel()
        try vm.importFloorPlan(imageData: photo, name: "Flat")

        await measure(vm)

        #expect(vm.errorMessage != nil)
        #expect(surveys().count == 100)
    }

    @Test func aPointThatLandsWhileClearIsAskedIsClearedAndUndoBringsItBack() async throws {
        let vm = viewModel()
        try vm.loadProject(from: stored("Flat", points: 2, at: "Flat.netmonsurvey"))
        let asked = vm.surveyNumber
        await measure(vm)

        vm.clearMeasurements(surveyNumber: asked)

        #expect(try pointsOnDisk("Flat.netmonsurvey") == 0)
        vm.undo()
        #expect(try pointsOnDisk("Flat.netmonsurvey") == 3)
    }

    @Test func aSwapThatFailsLeavesThePreviousSurveyAndSaysSo() throws {
        let vm = viewModel()
        try vm.loadProject(from: stored("Flat", points: 2, at: "Flat.netmonsurvey"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        vm.measurementPoints = []

        vm.autoSave()

        #expect(vm.errorMessage != nil)
        #expect(try pointsOnDisk("Flat.netmonsurvey") == 2)
    }
}

// MARK: - Opening a survey without measurements (#1028)

@Suite("Opening a heatmap survey without measurements (#1028)")
@MainActor
struct HeatmapOpenUnmeasuredSurveyTests {
    /// The first survey's map is neither on screen nor in an exported picture.
    @Test func theOtherSurveysMapIsGone() async throws {
        let files = throwawayHeatmapFiles()
        let folder = throwawayHeatmapFolder()
        let measured = folder.appendingPathComponent("Measured.netmonsurvey")
        let unmeasured = folder.appendingPathComponent("Unmeasured.netmonsurvey")
        try files.save(project: project(rssi: [-40, -60, -80]), to: measured)
        try files.save(project: project(rssi: []), to: unmeasured)
        let neverHadAMap = HeatmapSurveyViewModel(service: MockHeatmapService(), fileManager: files)
        try neverHadAMap.loadProject(from: unmeasured)
        let planOnly = try #require(neverHadAMap.exportImage()?.pngData())

        let vm = HeatmapSurveyViewModel(service: MockHeatmapService(), fileManager: files)
        try vm.loadProject(from: measured)
        await vm.renderTask?.value
        try #require(vm.heatmapImage != nil, "the first survey's map is shown")
        try vm.loadProject(from: unmeasured)

        #expect(vm.heatmapImage == nil)
        #expect(!vm.isHeatmapGenerated)
        #expect(vm.exportImage()?.pngData() == planOnly)
    }

    private let size = CGSize(width: 100, height: 100)

    private func project(rssi: [Int]) throws -> SurveyProject {
        let plan = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return try SurveyProject(
            name: "Example",
            floorPlan: FloorPlan(
                imageData: #require(plan.pngData()), widthMeters: 10, heightMeters: 10, pixelWidth: 100, pixelHeight: 100
            ),
            measurementPoints: rssi.enumerated().map { MeasurementPoint(floorPlanX: 0.2 + Double($0) / 4, floorPlanY: 0.5, rssi: $1) }
        )
    }
}

// MARK: - The map's place on the plan (#1258)

@Suite("Heatmap on a plan that isn't square (#1258)")
@MainActor
struct HeatmapPlanShapeTests {
    /// 24 strong points and a weak one near the top right corner, as the canvas shows them with 20 points of room around it.
    @Test(arguments: [CGSize(width: 400, height: 300), CGSize(width: 300, height: 400), CGSize(width: 300, height: 300)])
    func theMapCoversThePlanAndTheWeakColourIsAtTheWeakPoint(plan: CGSize) async throws {
        let vm = try await opened(plan)

        let canvas = HeatmapCanvasView(viewModel: vm).frame(width: plan.width, height: plan.height).padding(20)
        let picture = try #require(ImageRenderer(content: canvas).cgImage)
        try #require(picture.width == Int(plan.width) + 40)

        // Beside the point, clear of its dot.
        let weak = try pixel(of: picture, x: 20 + plan.width * 0.9 - 14, y: 20 + plan.height * 0.1 + 14)
        #expect(weak[2] > weak[0], "blue for weak, at the weak point: \(weak)")
        let strong = try pixel(of: picture, x: 20 + plan.width * 0.1 + 14, y: 20 + plan.height * 0.9 - 14)
        #expect(strong[0] > strong[2], "no blue at a strong point: \(strong)")
        #expect(try pixel(of: picture, x: 20 + plan.width / 2, y: 10)[3] == 0, "nothing above the plan")
        #expect(try pixel(of: picture, x: 10, y: 20 + plan.height / 2)[3] == 0, "nothing beside the plan")
    }

    /// The picture Share sends, through the call it makes: the plan in its own proportions (#1264).
    @Test(arguments: zip(
        [CGSize(width: 400, height: 300), CGSize(width: 300, height: 400), CGSize(width: 300, height: 300)],
        [CGSize(width: 1024, height: 768), CGSize(width: 768, height: 1024), CGSize(width: 1024, height: 1024)]
    ))
    func theSharedPictureHasThePlansShapeWithTheWeakPointInItsPlace(plan: CGSize, shared: CGSize) async throws {
        let picture = try #require(try await opened(plan).exportImage())
        #expect(picture.size == shared)

        // Beside the point, clear of its dot.
        let image = try #require(picture.cgImage)
        let (width, height) = (CGFloat(image.width), CGFloat(image.height))
        let weak = try pixel(of: image, x: width * 0.87, y: height * 0.13)
        #expect(weak[2] > weak[0], "blue for weak, at the weak point: \(weak)")
        let strong = try pixel(of: image, x: width * 0.13, y: height * 0.87)
        #expect(strong[0] > strong[2], "no blue at a strong point: \(strong)")

        // Its dot has a white middle. Measured in the plan's proportions, not in whatever size came out.
        let (x, y) = (shared.width * 0.9 * picture.scale, shared.height * 0.1 * picture.scale)
        let middle = try pixel(of: image, x: x, y: y)
        #expect(middle[0 ..< 3].allSatisfy { $0 > 140 }, "the dot, at the weak point: \(middle)")
        let beside = try pixel(of: image, x: x - 14 * picture.scale, y: y)
        #expect(beside[0] < 140, "no dot beside it: \(beside)")
    }

    /// On a light plan, the usual kind, strong is green, weak is blue, and the plan shows between them (#1270).
    @Test func theSharedPictureOfALightPlanHasTheMapsColours() async throws {
        let points = [(0.25, -50), (0.75, -85)].map { MeasurementPoint(floorPlanX: $0, floorPlanY: 0.5, rssi: $1) }
        let image = try #require(try await opened(CGSize(width: 400, height: 300), white: 242 / 255, points: points).exportImage()?.cgImage)
        // Beside the points, clear of their dots, and halfway between them.
        let colors = try [0.275, 0.775, 0.5].map { try pixel(of: image, x: CGFloat(image.width) * $0, y: CGFloat(image.height) / 2) }
        let (strong, weak, gap) = (colors[0], colors[1], colors[2])
        #expect(strong[1] > 220 && strong[0] < 190 && strong[2] < 110, "green: \(strong)")
        #expect(weak[2] > 220 && weak[0] < 110 && weak[1] < 110, "blue: \(weak)")
        #expect(gap[0 ..< 3].allSatisfy { abs(Int($0) - 242) <= 3 }, "the plan: \(gap)")
    }

    /// The survey on this plan, opened from its file, with its map drawn.
    private func opened(_ plan: CGSize, white: CGFloat = 0, points: [MeasurementPoint]? = nil) async throws -> HeatmapSurveyViewModel {
        let files = throwawayHeatmapFiles()
        let file = throwawayHeatmapFolder().appendingPathComponent("Example.netmonsurvey")
        try files.save(project: survey(on: plan, white: white, points: points), to: file)
        let vm = HeatmapSurveyViewModel(service: MockHeatmapService(), fileManager: files)
        try vm.loadProject(from: file)
        await vm.renderTask?.value
        try #require(vm.heatmapImage != nil)
        return vm
    }

    private func survey(on plan: CGSize, white: CGFloat, points: [MeasurementPoint]?) throws -> SurveyProject {
        let image = UIGraphicsImageRenderer(size: plan).pngData {
            UIColor(white: white, alpha: 1).setFill()
            $0.fill(CGRect(origin: .zero, size: plan))
        }
        let spots = [0.1, 0.3, 0.5, 0.7, 0.9]
        return SurveyProject(
            name: "Example",
            floorPlan: FloorPlan(
                imageData: image, widthMeters: 10, heightMeters: 10, pixelWidth: Int(plan.width), pixelHeight: Int(plan.height)
            ),
            measurementPoints: points ?? spots.flatMap { y in
                spots.map { MeasurementPoint(floorPlanX: $0, floorPlanY: y, rssi: $0 == 0.9 && y == 0.1 ? -85 : -40) }
            }
        )
    }

    func pixel(of picture: CGImage, x: CGFloat, y: CGFloat) throws -> [UInt8] {
        let dot = try #require(picture.cropping(to: CGRect(x: x.rounded(), y: y.rounded(), width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        try #require(CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )).draw(dot, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return rgba
    }
}

// MARK: - Renders that end late (#999)

@Suite("Heatmap renders that end late (#999)")
@MainActor
struct HeatmapLateRenderTests {
    enum Emptying: CaseIterable {
        case filterWithoutMeasurements, startSurvey, clear
    }

    /// The render can only land once the test gives up the main actor, so it always ends after the map is emptied.
    @Test(arguments: Emptying.allCases)
    func aRunningRenderCantBringBackAnEmptiedMap(emptying: Emptying) async throws {
        let vm = surveyed(first: 20, second: 2)
        vm.updateHeatmap()
        let render = try #require(vm.renderTask)

        switch emptying {
        case .filterWithoutMeasurements:
            vm.selectedAPFilter = "02:00:00:00:00:83"
            vm.updateHeatmap()
        case .startSurvey:
            vm.startSurvey()
            #expect(vm.isSurveying)
        case .clear:
            vm.clearMeasurements()
        }
        await render.value

        #expect(vm.heatmapImage == nil)
        #expect(!vm.isHeatmapGenerated)
    }

    /// `left` points stay on the survey.
    @Test(arguments: [0, 3]) func aPointUndoneDuringTheFirstDrawIsNotInTheMap(left: Int) async throws {
        let vm = surveyed(first: left, second: 0)
        let taken = MeasurementPoint(floorPlanX: 0.9, floorPlanY: 0.9, rssi: -85, bssid: Self.first)
        vm.state.recordMeasurement(taken)
        let withThePoint = try #require(rendered(vm, from: Self.first))
        vm.updateHeatmap()
        let firstDraw = try #require(vm.renderTask)

        vm.undo()
        // No `await` since the draw began, so it hasn't landed.
        let lastDraw = try #require(vm.renderTask)
        await firstDraw.value
        await lastDraw.value

        #expect(vm.measurementPoints.count == left)
        let withoutIt = left == 0 ? nil : rendered(vm, from: Self.first)
        #expect(withoutIt != withThePoint)
        #expect(picture(vm.heatmapImage) == withoutIt)
        #expect(vm.isHeatmapGenerated == (left > 0))
    }

    /// The order isn't forced: the first survey is big enough that its render ends last.
    @Test func aSlowRenderCantReplaceTheQuickOneAskedForAfterIt() async throws {
        let vm = surveyed(first: 300, second: 2)
        let quickPicture = try #require(rendered(vm, from: Self.second))

        let slow = try render(vm, from: Self.first)
        let quick = try render(vm, from: Self.second)
        await quick.value
        await slow.value

        #expect(picture(vm.heatmapImage) == quickPicture)
    }

    /// While someone drags a slider a newer render is always asked for: the map must keep changing.
    @Test func aQuickRenderIsShownWhileANewerOneRuns() async throws {
        let vm = surveyed(first: 300, second: 2)
        let quickPicture = try #require(rendered(vm, from: Self.second))
        let slowPicture = try #require(rendered(vm, from: Self.first))

        let quick = try render(vm, from: Self.second)
        let slow = try render(vm, from: Self.first)
        await quick.value
        #expect(picture(vm.heatmapImage) == quickPicture)

        await slow.value
        #expect(picture(vm.heatmapImage) == slowPicture)
    }

    // MARK: - A survey of two access points

    private static let first = "02:00:00:00:00:81"
    private static let second = "02:00:00:00:00:82"

    private func surveyed(first: Int, second: Int) -> HeatmapSurveyViewModel {
        let vm = HeatmapSurveyViewModel(service: MockHeatmapService(), fileManager: throwawayHeatmapFiles())
        vm.importFloorPlan(imageData: Data([1]), width: 100, height: 100)
        vm.skipCalibration()
        vm.measurementPoints = points(first, at: Self.first) + points(second, at: Self.second)
        return vm
    }

    private func points(_ count: Int, at bssid: String) -> [MeasurementPoint] {
        (0 ..< count).map { number in
            MeasurementPoint(
                floorPlanX: Double(number % 20) / 20, floorPlanY: Double(number / 20 % 20) / 20, rssi: -40 - number % 40, bssid: bssid
            )
        }
    }

    /// Asks for the map of one access point.
    private func render(_ vm: HeatmapSurveyViewModel, from bssid: String) throws -> Task<Void, Never> {
        vm.selectedAPFilter = bssid
        vm.updateHeatmap()
        return try #require(vm.renderTask)
    }

    private func rendered(_ vm: HeatmapSurveyViewModel, from bssid: String) -> Data? {
        picture(HeatmapRenderer(configuration: .init(opacity: vm.heatmapOpacity)).render(
            points: vm.measurementPoints.filter { $0.bssid == bssid }, visualization: vm.selectedVisualization, colorScheme: vm.selectedColorScheme
        ))
    }

    private func picture(_ image: CGImage?) -> Data? {
        image?.dataProvider?.data as Data?
    }
}
