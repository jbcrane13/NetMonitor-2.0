import Foundation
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

    private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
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
        service.beforeAnswer = { for await _ in hold {} }
        let other = try stored("Other", points: 0, at: "Other.netmonsurvey")
        let vm = viewModel()
        try vm.importFloorPlan(imageData: photo, name: "Flat")
        let measurement = Task { await measure(vm) }
        await waitUntil { service.measureCallCount == 1 }
        try #require(service.measureCallCount == 1)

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

        #expect(vm.errorMessage != nil)
        #expect(try pointsOnDisk("Flat.netmonsurvey") == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Flat.netmonsurvey"])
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
