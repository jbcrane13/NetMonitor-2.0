import CoreLocation
import Foundation
import NetMonitorCore
import Testing
@testable import NetMonitor_macOS

/// Opening something else over a survey with unsaved work asks first (#680).
@Suite("Heatmap replace survey (#680)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct HeatmapReplaceSurveyTests {
    private let files = SurveyFixture()

    // MARK: - Every way in

    /// What reaches the view model from Finder and Open, both imports, and Photos.
    enum WayIn: CaseIterable {
        case survey, blueprint, floorPlanFile, photo
    }

    @Test(arguments: WayIn.allCases)
    func unsavedWorkStaysUntilTheAnswer(_ way: WayIn) async throws {
        let model = try unsavedModel()
        let kept = model.measurementPoints

        try await open(way, in: model)
        #expect(model.waitingReplacement != nil, "it asks")
        #expect(model.surveyProject?.name == SurveyFixture.inProgress.name)
        #expect(model.measurementPoints == kept)

        model.answerReplacement(replace: false)
        #expect(model.waitingReplacement == nil)
        #expect(model.measurementPoints == kept, "Cancel keeps the survey")
        #expect(model.hasUnsavedChanges)

        try await open(way, in: model)
        model.answerReplacement(replace: true)
        #expect(model.surveyProject?.name != SurveyFixture.inProgress.name, "Don't Save opens the new one")
        #expect(!model.hasUnsavedChanges)
        #expect(model.errorMessage == nil)
    }

    @Test(arguments: WayIn.allCases)
    func aSurveyWithNothingUnsavedIsReplacedWithoutAsking(_ way: WayIn) async throws {
        let model = WiFiHeatmapViewModel(heatmapService: MockNoSignal(), seededSurvey: SurveyFixture.inProgress)
        try await open(way, in: model)
        #expect(model.waitingReplacement == nil)
        #expect(model.surveyProject?.name != SurveyFixture.inProgress.name)
    }

    @Test(arguments: [false, true])
    func aFileThatFailsToOpenKeepsTheSurvey(wasDeleted: Bool) throws {
        let model = try unsavedModel()
        let kept = model.measurementPoints
        let url = try files.saved()
        model.open(url, with: model.openFile)
        // It breaks, or goes, while the question is up.
        try FileManager.default.removeItem(at: wasDeleted ? url : url.appendingPathComponent("survey.json"))

        model.answerReplacement(replace: true)
        #expect(model.errorMessage != nil)
        #expect(model.surveyProject?.name == SurveyFixture.inProgress.name)
        #expect(model.measurementPoints == kept)
        #expect(model.hasUnsavedChanges)
    }

    @Test(arguments: [Data(), Data("not an image".utf8)])
    func aSurveyWhoseFloorPlanIsBrokenIsRefused(image: Data) throws {
        let model = try unsavedModel()
        let kept = model.measurementPoints
        let plan = FloorPlan(imageData: image, widthMeters: 10, heightMeters: 10, pixelWidth: 100, pixelHeight: 80, origin: .imported)
        let url = files.temporaryURL()
        try ProjectSaveLoadManager().save(project: SurveyProject(name: "Broken", floorPlan: plan), to: url)

        model.open(url, with: model.openFile)
        model.answerReplacement(replace: true)
        #expect(model.errorMessage != nil)
        #expect(model.measurementPoints == kept)
        model.undo()
        #expect(model.measurementPoints.count == kept.count + 1, "Undo still brings the deleted point back")
        #expect(Array(model.measurementPoints.dropFirst()) == kept)
    }

    /// It could be saved, but the saved survey would never open again.
    @Test func aBlueprintThatCannotBeDrawnIsRefused() throws {
        let model = WiFiHeatmapViewModel(heatmapService: MockNoSignal(), seededSurvey: SurveyFixture.inProgress)
        let kept = model.measurementPoints

        try model.open(blueprint(svg: Data("not a drawing".utf8)), with: model.importBlueprint)
        #expect(model.errorMessage != nil)
        #expect(model.surveyProject?.name == SurveyFixture.inProgress.name)
        #expect(model.measurementPoints == kept)
    }

    @Test func aPhotoStillLoadingGivesWayToAFileOpenedSince() async throws {
        let model = WiFiHeatmapViewModel(heatmapService: MockNoSignal(), seededSurvey: SurveyFixture.inProgress)
        let url = try files.saved()
        await model.importPhoto {
            model.open(url, with: model.openFile)
            return makeTestPNGData()
        }
        #expect(model.surveyProject?.name == "Downstairs")
    }

    @Test(arguments: [true, false])
    func pickingAPhotoDropsTheOlderFileWaiting(photoLoads: Bool) async throws {
        let model = try unsavedModel()
        let kept = model.measurementPoints
        try model.open(files.saved(), with: model.openFile)
        try #require(model.waitingReplacement != nil)

        await model.importPhoto {
            #expect(model.waitingReplacement == nil, "nothing left to ask about while the photo loads")
            return photoLoads ? makeTestPNGData() : nil
        }
        #expect((model.waitingReplacement != nil) == photoLoads)
        #expect(model.measurementPoints == kept)
        model.answerReplacement(replace: true)
        #expect(model.surveyProject?.name == (photoLoads ? "Photo Import" : SurveyFixture.inProgress.name), "the older file never opens")
        #expect(model.errorMessage == nil)
    }

    @Test func aPhotoStillLoadingLeavesTheNewerFileWaiting() async throws {
        let model = try unsavedModel()
        let url = try files.saved()
        await model.importPhoto {
            model.open(url, with: model.openFile)
            return makeTestPNGData()
        }
        model.answerReplacement(replace: true)
        #expect(model.surveyProject?.name == "Downstairs")
    }

    /// The same file by another path, as Finder and the save panel can name it.
    @Test(arguments: ["same", "symlink", "case"])
    func theFileBeingOpenedIsNeverWritten(path: String) throws {
        let model = try unsavedModel()
        let waiting = try files.saved()
        let before = try files.contents(of: waiting)
        model.open(waiting, with: model.openFile)
        var target = waiting
        if path == "symlink" {
            let link = files.temporaryURL("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: waiting.deletingLastPathComponent())
            target = link.appendingPathComponent(waiting.lastPathComponent)
        } else if path == "case" {
            target = waiting.deletingLastPathComponent().appendingPathComponent(waiting.lastPathComponent.uppercased())
        }

        #expect(throws: (any Error).self) { try model.saveProject(to: target) }
        #expect(try files.contents(of: waiting) == before)
        #expect(model.hasUnsavedChanges)
        #expect(model.waitingReplacement != nil)

        // Once open, it is the user's own file and saves as usual.
        model.answerReplacement(replace: true)
        model.clearMeasurements()
        try model.saveProject(to: waiting)
        #expect(!model.hasUnsavedChanges)
    }

    // MARK: - What counts as unsaved

    @Test func savingMarksOnlyWhatWasWritten() throws {
        let model = try unsavedModel()
        let written = model.measurementPoints
        let url = files.temporaryURL()
        try model.saveProject(to: url)
        #expect(!model.hasUnsavedChanges)

        model.state.recordMeasurement(MeasurementPoint(floorPlanX: 0.5, floorPlanY: 0.5, rssi: -60))
        #expect(model.hasUnsavedChanges)
        #expect(try ProjectSaveLoadManager().load(from: url).measurementPoints.map(\.id) == written.map(\.id))
        model.undo()
        #expect(!model.hasUnsavedChanges, "back to what was written")
    }

    @Test func aFailedSaveStaysUnsaved() throws {
        let model = try unsavedModel()
        #expect(throws: (any Error).self) { try model.saveProject(to: URL(fileURLWithPath: "/dev/null/survey.netmonsurvey")) }
        #expect(model.hasUnsavedChanges)
    }

    @Test func aFreshFloorPlanIsSavedAndDeletingEveryPointIsNot() throws {
        let model = WiFiHeatmapViewModel(heatmapService: MockNoSignal(), seededSurvey: nil)
        #expect(!model.hasUnsavedChanges)
        try model.importFloorPlan(imageData: makeTestPNGData(), name: "Fresh")
        #expect(!model.hasUnsavedChanges)
        model.state.addCalibrationPoint(at: CGPoint(x: 0.1, y: 0.1))
        model.state.addCalibrationPoint(at: CGPoint(x: 0.9, y: 0.1))
        model.completeCalibration(withDistance: 6)
        #expect(model.hasUnsavedChanges, "calibrated")

        try model.loadProject(from: files.saved())
        #expect(!model.hasUnsavedChanges)
        model.clearMeasurements()
        #expect(model.measurementPoints.isEmpty)
        #expect(model.hasUnsavedChanges, "emptied")
    }

    // MARK: - A replaced survey's late work

    @Test func aRenderOfTheReplacedSurveyIsIgnored() async throws {
        let model = WiFiHeatmapViewModel(heatmapService: MockNoSignal(), seededSurvey: nil)
        model.state.setProject(SurveyFixture.inProgress)
        let url = try files.saved(points: [])

        // The render can only land once the test gives up the main actor, so it always ends after the replacement.
        model.generateHeatmap()
        let render = try #require(model.renderTask)
        try model.loadProject(from: url)
        await render.value

        #expect(model.surveyProject?.name == "Downstairs")
        #expect(model.heatmapCGImage == nil, "the old heatmap must not land on the new floor plan")
        #expect(!model.isHeatmapGenerated)
    }

    @Test func aMeasurementOfTheReplacedSurveyIsIgnored() async throws {
        let wifi = MockHeldWiFi()
        defer { wifi.release() }
        let model = WiFiHeatmapViewModel(heatmapService: MockNoSignal(), seededSurvey: SurveyFixture.inProgress)
        model.setupEngine(wifiService: wifi)
        model.startSurvey()

        let measurement = Task { await model.takeMeasurement(at: CGPoint(x: 0.5, y: 0.5)) }
        try await HostedWindow.waitUntil("the reading starts") { wifi.isHolding }
        try model.loadProject(from: files.saved())
        #expect(!model.isSurveying)
        wifi.release()
        await measurement.value
        #expect(model.measurementPoints.map(\.rssi) == [-71], "the old measurement must not land in the new survey")
        #expect(!model.isMeasuring)

        wifi.holdsReadings = false
        await model.takeMeasurement(at: CGPoint(x: 0.5, y: 0.5))
        #expect(model.measurementPoints.map(\.rssi) == [-71, -50], "the new survey can be measured")
    }

    // MARK: - Fixtures

    private func unsavedModel() throws -> WiFiHeatmapViewModel {
        let model = WiFiHeatmapViewModel(heatmapService: MockNoSignal(), seededSurvey: SurveyFixture.inProgress)
        try model.deletePoint(id: #require(model.measurementPoints.first).id)
        try #require(model.hasUnsavedChanges)
        return model
    }

    private func blueprint(svg: Data) throws -> URL {
        let floor = BlueprintFloor(svgData: svg, widthMeters: 8, heightMeters: 6, roomLabels: [], wallSegments: [])
        let url = files.temporaryURL("netmonblueprint")
        try BlueprintSaveLoadManager().save(
            project: BlueprintProject(name: "Room scan", floors: [floor], metadata: BlueprintMetadata()), to: url
        )
        return url
    }

    private func open(_ way: WayIn, in model: WiFiHeatmapViewModel) async throws {
        switch way {
        case .survey:
            var pending: URL? = try files.saved()
            model.openPendingFile(&pending)
        case .blueprint:
            let svg = SVGFloorPlanGenerator.generateSVG(walls: [], roomLabels: [], widthMeters: 8, heightMeters: 6)
            let url = try blueprint(svg: svg)
            model.open(url, with: model.importBlueprint)
        case .floorPlanFile:
            let url = files.temporaryURL("png")
            try makeTestPNGData().write(to: url)
            model.open(url, with: model.importFloorPlan)
        case .photo:
            await model.importPhoto { makeTestPNGData() }
        }
    }
}

/// Holds a Wi-Fi reading until the test lets it go.
@MainActor
private final class MockHeldWiFi: WiFiInfoServiceProtocol {
    var holdsReadings = true
    private var held: CheckedContinuation<Void, Never>?
    var isHolding: Bool { held != nil }
    let currentWiFi: WiFiInfo? = WiFiInfo(ssid: "TestNet", signalDBm: -50)
    let isLocationAuthorized = true
    let authorizationStatus = CLAuthorizationStatus.authorizedAlways
    func release() {
        held?.resume()
        held = nil
    }

    func requestLocationPermission() {}
    func refreshWiFiInfo() {}

    func fetchCurrentWiFi() async -> WiFiInfo? {
        if holdsReadings {
            await withCheckedContinuation { held = $0 }
        }
        return currentWiFi
    }
}
