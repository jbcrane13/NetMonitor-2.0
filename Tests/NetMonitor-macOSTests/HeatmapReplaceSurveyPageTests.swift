import AppKit
import NetMonitorCore
import PDFKit
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// The question on the real heatmap page when something else opens over a survey with unsaved work (#680).
@Suite("Heatmap replace survey, on the page (#680)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct HeatmapReplaceSurveyPageTests {
    private let files = SurveyFixture()

    @Test func aFileFromFinderAsksAndCancelKeepsTheSurvey() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        let kept = try await page.makeUnsavedChange()

        page.finder.url = try files.saved()
        try await HostedWindow.waitUntil("the question") { page.window.isAsking }
        #expect(page.window.canvas?.measurementPoints == kept)

        #expect(page.window.pressInDialog("Cancel"))
        try await HostedWindow.waitUntil("the question goes") { page.window.window.attachedSheet == nil }
        #expect(page.window.canvas?.measurementPoints == kept)
    }

    @Test func savingAsksOnceAndThenOpensTheFile() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        let kept = try await page.makeUnsavedChange()
        let saved = files.temporaryURL()
        let late = MeasurementPoint(floorPlanX: 0.5, floorPlanY: 0.5, rssi: -60)
        page.savePanel.answer = {
            // Auto-capture goes on while the panel is up.
            page.model.state.recordMeasurement(late)
            return saved
        }

        page.finder.url = try files.saved()
        try await HostedWindow.waitUntil("the question") { page.window.isAsking }
        #expect(page.window.pressInDialog("Save…"))
        try await HostedWindow.waitUntil("the file opens") { page.window.canvas?.measurementPoints.map(\.rssi) == [-71] }
        try await HostedWindow.waitUntil("the question goes") { page.window.window.attachedSheet == nil }

        #expect(page.savePanel.timesShown == 1)
        #expect(page.savePanel.pageKeptRunning)
        #expect(!page.savePanel.wasCovered, "the question must not come back over the save panel")
        #expect(page.window.sheetsShown == 1)
        #expect(try ProjectSaveLoadManager().load(from: saved).measurementPoints.map(\.id) == kept.map(\.id) + [late.id])
    }

    @Test func aCancelledSaveKeepsTheSurveyAndLeavesNoQuestion() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        let kept = try await page.makeUnsavedChange()

        page.finder.url = try files.saved()
        try await HostedWindow.waitUntil("the question") { page.window.isAsking }
        #expect(page.window.pressInDialog("Save…"))
        try await HostedWindow.waitUntil("the save panel closes") { page.savePanel.timesClosed == 1 }
        try await HostedWindow.waitUntil("the question goes") { page.window.window.attachedSheet == nil }

        #expect(page.savePanel.pageKeptRunning)
        #expect(!page.savePanel.wasCovered, "the question must not come back over the save panel")
        #expect(page.window.sheetsShown == 1)
        #expect(page.model.waitingReplacement == nil)
        #expect(page.window.canvas?.measurementPoints == kept)
    }

    @Test func savingOverTheFileBeingOpenedWritesNothingAndAsksAgain() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        let own = try files.saved(points: [-65, -66])
        page.finder.url = own
        try await HostedWindow.waitUntil("the user's survey") { page.window.canvas?.measurementPoints.count == 2 }
        let point = try #require(page.window.canvas?.measurementPoints.first)
        page.window.canvas?.onPointDelete?(point.id)
        try await HostedWindow.waitUntil("the point goes") { page.window.canvas?.measurementPoints.count == 1 }
        try await page.waitForNextFrame()
        let waiting = try files.saved()
        let before = try [files.contents(of: own), files.contents(of: waiting)]
        page.savePanel.answer = { waiting }

        page.finder.url = waiting
        try await HostedWindow.waitUntil("the question") { page.window.isAsking }
        #expect(page.window.pressInDialog("Save…"))
        try await HostedWindow.waitUntil("the reason") { page.window.dialogTexts.contains { $0.contains("the file you're opening") } }
        #expect(try [files.contents(of: own), files.contents(of: waiting)] == before, "both files are untouched")
        #expect(page.window.pressInDialog("OK"))
        try await HostedWindow.waitUntil("the question comes back") { page.window.isAsking }
        #expect(page.window.canvas?.measurementPoints.map(\.rssi) == [-66])

        let saved = files.temporaryURL()
        page.savePanel.answer = { saved }
        #expect(page.window.pressInDialog("Save…"))
        try await HostedWindow.waitUntil("the file opens") { page.window.canvas?.measurementPoints.map(\.rssi) == [-71] }
        #expect(try ProjectSaveLoadManager().load(from: saved).measurementPoints.map(\.rssi) == [-66])
    }

    /// Finder hands over a file behind the save panel, before the page has taken it, and the user saves over that very file.
    @Test(arguments: [true, false])
    func savingOverAFileThePageHasNotTakenYetWritesNothing(unsaved: Bool) async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        let own = try files.saved(points: [-65, -66])
        page.finder.url = own
        try await HostedWindow.waitUntil("the user's survey") { page.window.canvas?.measurementPoints.count == 2 }
        if unsaved {
            let point = try #require(page.window.canvas?.measurementPoints.first)
            page.window.canvas?.onPointDelete?(point.id)
            try await HostedWindow.waitUntil("the point goes") { page.window.canvas?.measurementPoints.count == 1 }
        }
        let arriving = try files.saved()
        let before = try [files.contents(of: own), files.contents(of: arriving)]
        page.savePanel.answer = {
            page.finder.url = arriving
            return arriving
        }

        try await page.waitForNextFrame()
        page.window.pressCommand("s")
        try await HostedWindow.waitUntil("the reason") { page.window.dialogTexts.contains { $0.contains("the file you're opening") } }
        #expect(try [files.contents(of: own), files.contents(of: arriving)] == before, "both files are untouched")
        #expect(page.window.pressInDialog("OK"))
        // The save was refused, so the survey stays until the user answers, even with nothing unsaved.
        try await HostedWindow.waitUntil("the question") { page.window.isAsking }
        #expect(page.window.canvas?.measurementPoints.map(\.rssi) == (unsaved ? [-66] : [-65, -66]))
        #expect(page.window.pressInDialog("Don't Save"))
        try await HostedWindow.waitUntil("the file opens") { page.window.canvas?.measurementPoints.map(\.rssi) == [-71] }
    }

    @Test func aFileArrivingDuringACancelledSaveIsAskedAbout() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        let kept = try await page.makeUnsavedChange()
        let newer = try files.saved(points: [-60])
        page.savePanel.answer = {
            page.finder.url = newer
            return nil
        }

        page.finder.url = try files.saved()
        try await HostedWindow.waitUntil("the question") { page.window.isAsking }
        try await page.waitForNextFrame()
        #expect(page.window.pressInDialog("Save…"))
        try await HostedWindow.waitUntil("the save panel closes") { page.savePanel.timesClosed == 1 }
        #expect(!page.savePanel.wasCovered)
        try await HostedWindow.waitUntil("the question about the newer file") { page.window.isAsking }
        #expect(page.window.canvas?.measurementPoints == kept)
        #expect(page.window.pressInDialog("Don't Save"))
        try await HostedWindow.waitUntil("the newer file opens") { page.window.canvas?.measurementPoints.map(\.rssi) == [-60] }
    }

    /// ⌘S, and a file arrives while its panel is up. The page may take Finder's file only once the panel closes,
    /// so the other route hands it straight to the page's model.
    @Test(arguments: [true, false], [true, false])
    func aFileArrivingDuringAnOrdinarySaveWaitsForThePanel(saves: Bool, fromFinder: Bool) async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        let kept = try await page.makeUnsavedChange()
        let arriving = try files.saved()
        let saved = files.temporaryURL()
        page.savePanel.answer = {
            if fromFinder {
                page.finder.url = arriving
            } else {
                page.model.open(arriving, with: page.model.openFile)
            }
            return saves ? saved : nil
        }

        page.window.pressCommand("s")
        try await HostedWindow.waitUntil("the save panel closes") { page.savePanel.timesClosed == 1 }
        #expect(!page.savePanel.wasCovered, "the question must not cover the save panel")
        if saves {
            try await HostedWindow.waitUntil("the file opens") { page.window.canvas?.measurementPoints.map(\.rssi) == [-71] }
            #expect(page.window.sheetsShown == 0, "nothing was unsaved, so nothing to ask")
            #expect(try ProjectSaveLoadManager().load(from: saved).measurementPoints.map(\.id) == kept.map(\.id))
        } else {
            try await HostedWindow.waitUntil("the question") { page.window.isAsking }
            #expect(page.window.canvas?.measurementPoints == kept)
        }
    }

    /// The survey has nothing unsaved, so the file needs no question. It still waits, or ⌘S would write its content.
    @Test(arguments: [true, false])
    func aFileArrivingDuringTheSaveOfACleanSurveyWaitsForThePanel(saves: Bool) async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        let own = try files.saved(points: [-65, -66])
        page.finder.url = own
        try await HostedWindow.waitUntil("the user's survey") { page.window.canvas?.measurementPoints.count == 2 }
        let arriving = try files.saved()
        page.savePanel.answer = {
            page.model.open(arriving, with: page.model.openFile)
            return saves ? own : nil
        }

        page.window.pressCommand("s")
        try await HostedWindow.waitUntil("the save panel closes") { page.savePanel.timesClosed == 1 }
        #expect(try ProjectSaveLoadManager().load(from: own).measurementPoints.map(\.rssi) == [-65, -66], "the survey keeps its file")
        try await HostedWindow.waitUntil("the file opens") { page.window.canvas?.measurementPoints.map(\.rssi) == [-71] }
        #expect(page.window.sheetsShown == 0, "nothing was unsaved, so nothing to ask")
    }

    @Test func aSecondFileLeavesOneQuestionAndTheNewestOpens() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        _ = try await page.makeUnsavedChange()

        page.finder.url = try files.saved()
        try await HostedWindow.waitUntil("the question") { page.window.isAsking }
        try await page.waitForNextFrame()
        page.finder.url = try files.saved(points: [-60])
        try await HostedWindow.waitUntil("the second file is taken") { page.finder.url == nil }
        #expect(page.window.pressInDialog("Don't Save"))
        try await HostedWindow.waitUntil("the newest file opens") { page.window.canvas?.measurementPoints.map(\.rssi) == [-60] }
        try await HostedWindow.waitUntil("the question goes") { page.window.window.attachedSheet == nil }
        #expect(page.window.sheetsShown == 1)
    }

    @Test func aFileGoneByTheAnswerShowsTheErrorAndKeepsTheSurvey() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        let kept = try await page.makeUnsavedChange()
        let url = try files.saved()

        page.finder.url = url
        try await HostedWindow.waitUntil("the question") { page.window.isAsking }
        try FileManager.default.removeItem(at: url)
        #expect(page.window.pressInDialog("Don't Save"))
        try await HostedWindow.waitUntil("the error") { page.window.dialogTexts.contains("Error") }
        #expect(page.window.pressInDialog("OK"))
        try await HostedWindow.waitUntil("the error goes") { page.window.window.attachedSheet == nil }
        #expect(page.window.canvas?.measurementPoints == kept)
    }

    @Test func aDamagedSurveySaysWhatIsWrongWithIt() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        try await HostedWindow.waitUntil("the seeded survey") { page.window.canvas?.measurementPoints.count == 25 }
        let damaged = try files.saved()
        try FileManager.default.removeItem(at: damaged.appendingPathComponent("survey.json"))

        page.finder.url = damaged
        try await HostedWindow.waitUntil("the error") { page.window.dialogTexts.contains("Error") }
        #expect(page.window.dialogTexts.contains("survey.json is missing from the survey bundle"))
        #expect(page.window.canvas?.measurementPoints.count == 25)
    }

    @Test func aDamagedBlueprintSaysWhatIsWrongWithIt() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        try await HostedWindow.waitUntil("the seeded survey") { page.window.canvas?.measurementPoints.count == 25 }
        let damaged = files.temporaryURL("netmonblueprint")
        try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: true)

        page.finder.url = damaged
        try await HostedWindow.waitUntil("the error") { page.window.dialogTexts.contains("Error") }
        #expect(page.window.dialogTexts.contains("blueprint.json is missing from the blueprint bundle"))
        #expect(page.window.canvas?.measurementPoints.count == 25)
    }

    @Test func aFailedSaveSaysWhy() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        try await HostedWindow.waitUntil("the seeded survey") { page.window.canvas?.measurementPoints.count == 25 }
        let folder = files.temporaryURL("readonly")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        page.savePanel.answer = { folder.appendingPathComponent("Office.netmonsurvey") }

        page.window.pressCommand("s")
        try await HostedWindow.waitUntil("the error") { page.window.dialogTexts.contains("Error") }
        #expect(page.window.dialogTexts.contains { $0.hasPrefix("Failed to write survey bundle: ") }, "\(page.window.dialogTexts)")
    }

    @Test func aFileArrivingDuringCalibrationAsksOnceTheSheetCloses() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        try await HostedWindow.waitUntil("the seeded survey") { page.window.canvas?.measurementPoints.count == 25 }
        // Uncalibrated, and the seeded survey has nothing unsaved: it opens without a question.
        page.finder.url = try files.saved()
        try await HostedWindow.waitUntil("the other survey") { page.window.canvas?.measurementPoints.map(\.rssi) == [-71] }
        let point = try #require(page.window.canvas?.measurementPoints.first)
        page.window.canvas?.onPointDelete?(point.id)
        page.window.canvas?.onTap?(CGPoint(x: 0.1, y: 0.5))
        page.window.canvas?.onTap?(CGPoint(x: 0.9, y: 0.5))
        try await HostedWindow.waitUntil("the calibration sheet") { page.window.window.attachedSheet != nil }

        try await page.waitForNextFrame()
        page.finder.url = try files.saved(points: [-60])
        try await HostedWindow.waitUntil("the file is taken") { page.finder.url == nil }
        #expect(page.window.canvas?.measurementPoints.isEmpty == true)
        #expect(page.window.pressReturnInDialog(), "Save Calibration")

        try await HostedWindow.waitUntil("the question") { page.window.isAsking }
        #expect(page.window.pressInDialog("Don't Save"))
        try await HostedWindow.waitUntil("the file opens") { page.window.canvas?.measurementPoints.map(\.rssi) == [-60] }
    }

    // MARK: - Wi-Fi that is on but hasn't joined a network (#1236)

    @Test func aPointMeasuredBeforeWiFiJoinsIsSavedAsNoReading() async throws {
        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let page = try HostedHeatmap(), wifi = MockHeldWiFi()
        defer { page.close() }
        wifi.holdsReadings = false
        wifi.currentWiFi = WiFiInfo(ssid: "Unknown", signalDBm: 0, channel: 6, noiseLevel: 0)
        page.model.setupEngine(wifiService: wifi)
        page.model.startSurvey()
        try await HostedWindow.waitUntil("the survey runs") { page.window.canvas?.isSurveying == true }

        page.window.canvas?.onTap?(CGPoint(x: 0.3, y: 0.4))
        try await HostedWindow.waitUntil("the first point") { page.window.canvas?.measurementPoints.count == 26 }
        let first = try #require(page.window.canvas?.measurementPoints.last)
        #expect(first.rssi == -100 && first.rssiUnavailable == true)
        wifi.currentWiFi = WiFiInfo(ssid: "TestNet", signalDBm: -55)
        page.window.canvas?.onTap?(CGPoint(x: 0.6, y: 0.4))
        try await HostedWindow.waitUntil("the second point") { page.window.canvas?.measurementPoints.count == 27 }
        let second = try #require(page.window.canvas?.measurementPoints.last)
        #expect(second.rssi == -55 && second.rssiUnavailable == nil && second.ssid == "TestNet")

        let saved = files.temporaryURL()
        page.savePanel.answer = { saved }
        page.window.pressCommand("s")
        try await HostedWindow.waitUntil("the file") { FileManager.default.fileExists(atPath: saved.path) }
        let reopened = try ProjectSaveLoadManager().load(from: saved).measurementPoints.suffix(2)
        #expect(reopened.map(\.rssi) == [-100, -55] && reopened.map(\.rssiUnavailable) == [true, nil])

        page.model.sidebarMode = .analyze
        try await HostedWindow.waitUntil("Statistics") { page.window.texts.contains("Max RSSI") }
        page.window.savePicture("1236-survey")
        try await HostedWindow.waitUntil("Max RSSI is the survey's best point") { page.window.texts.contains("-52 dBm") }
    }

    @Test func theLiveCardSaysNoWiFiUntilTheMacJoinsOne() async throws {
        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let signal = MockLiveSignal()
        let page = try HostedHeatmap(signal: signal)
        defer { page.close() }
        page.model.sidebarMode = .survey
        // The card says "No WiFi" before the first reading too, so wait for the page to have taken one.
        try await HostedWindow.waitUntil("a second reading") { signal.reads > 1 }
        page.window.savePicture("1236-live-card")
        try await HostedWindow.waitUntil("the card says No WiFi") { page.window.texts.contains("No WiFi") }
        #expect(!page.window.texts.contains("dBm · Excellent"))

        signal.rssi = -55
        try await HostedWindow.waitUntil("the card shows the signal") { page.window.texts.contains("-55") }
        try await HostedWindow.waitUntil("and its quality") { page.window.texts.contains("dBm · Good") }
    }
}

/// A point measured without a signal, on the real page (#1249).
@Suite("Heatmap point without a reading, on the page (#1249)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct HeatmapUnreadPointPageTests {
    @Test func aPointWithoutAReadingIsGreyAndSaysSoDuringAndAfterTheSurvey() async throws {
        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let page = try HostedHeatmap(), wifi = MockHeldWiFi()
        defer { page.close() }
        wifi.holdsReadings = false
        wifi.currentWiFi = nil
        page.model.setupEngine(wifiService: wifi)
        page.model.startSurvey()
        try await HostedWindow.waitUntil("the survey runs") { page.window.canvas?.isSurveying == true }

        let canvas = try #require(page.window.canvas)
        let spot = CGPoint(x: canvas.bounds.midX + 20, y: canvas.bounds.midY + 20)
        try canvas.mouseDown(with: canvas.event(.leftMouseDown, at: spot))
        try await HostedWindow.waitUntil("the point") { canvas.measurementPoints.count == 26 && !canvas.isMeasuring }
        #expect(canvas.measurementPoints.last?.rssiUnavailable == true)
        #expect(try canvas.ringIsGrey(at: spot), "during the survey")
        try canvas.mouseMoved(with: canvas.event(.mouseMoved, at: spot))
        page.window.savePicture("1249-survey")
        #expect(canvas.drawnText.contains("No signal reading"))
        #expect(!canvas.drawnText.contains("-100"))

        try canvas.mouseExited(with: canvas.event(.mouseMoved, at: spot))
        page.model.stopSurvey()
        try await HostedWindow.waitUntil("the finished map") { !canvas.isSurveying && canvas.heatmapCGImage != nil }
        #expect(try canvas.ringIsGrey(at: spot), "on the finished map")
        page.model.sidebarMode = .analyze
        try await HostedWindow.waitUntil("Statistics, with the point counted") { page.window.texts.contains("26") }
        page.window.savePicture("1249-finished")
        try await HostedWindow.waitUntil("the average of the other 25") { page.window.texts.contains("-57.1 dBm") }
        try await HostedWindow.waitUntil("the weakest reading") { page.window.texts.contains("-84 dBm") }
    }
}

/// What a hover says about the noise, on the real page (#1254).
@Suite("Heatmap hover without a noise reading, on the page (#1254)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct HeatmapUnreadNoisePageTests {
    @Test func aPointWithANoiseOfZeroHasNoSNRWhetherNewOrOld() async throws {
        let page = try HostedHeatmap(), wifi = MockHeldWiFi()
        defer { page.close() }
        wifi.holdsReadings = false
        page.model.setupEngine(wifiService: wifi)
        page.model.startSurvey()
        try await HostedWindow.waitUntil("the survey runs") { page.window.canvas?.isSurveying == true }
        let canvas = try #require(page.window.canvas)
        let spots = [20, 50, 80].map { CGPoint(x: canvas.bounds.midX + $0, y: canvas.bounds.midY + 20) }

        for (spot, noise) in [(spots[0], 0), (spots[2], -90)] {
            wifi.currentWiFi = WiFiInfo(ssid: "TestNet", signalDBm: -55, noiseLevel: noise, linkSpeed: noise == 0 ? nil : 866)
            let count = canvas.measurementPoints.count
            try canvas.mouseDown(with: canvas.event(.leftMouseDown, at: spot))
            try await HostedWindow.waitUntil("the point") { canvas.measurementPoints.count == count + 1 && !canvas.isMeasuring }
        }
        let clicked = canvas.measurementPoints.suffix(2)
        // Saved before the fix, halfway between the two.
        page.model.state.recordMeasurement(MeasurementPoint(
            floorPlanX: clicked.map(\.floorPlanX).reduce(0, +) / 2, floorPlanY: clicked.map(\.floorPlanY).reduce(0, +) / 2,
            rssi: -55, noiseFloor: 0, snr: -55, linkSpeed: 0
        ))
        try await HostedWindow.waitUntil("the old point") { canvas.measurementPoints.count == 28 }

        for (spot, name) in zip(spots, ["new", "old", "read"]) {
            try canvas.mouseMoved(with: canvas.event(.mouseMoved, at: spot))
            page.window.savePicture("1254-\(name)")
            #expect(canvas.drawnText.contains("-55 dBm"), "\(name)")
            #expect(canvas.drawnText.contains("SNR: 35 dB") == (name == "read"), "\(name)")
            #expect(canvas.drawnText.contains("SNR") == (name == "read"), "\(name)")
            #expect(canvas.drawnText.contains("Link: 866 Mbps") == (name == "read"), "\(name)")
            #expect(canvas.drawnText.contains("Link:") == (name == "read"), "\(name)")
        }
    }
}

/// Export > Export PDF on the real page, and the file it saves (#1257).
@Suite("Heatmap PDF export, on the page (#1257)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct HeatmapPDFExportPageTests {
    private let files = SurveyFixture()

    @Test func exportPDFSavesAReportWithItsText() async throws {
        let page = try HostedHeatmap(), saved = files.temporaryURL("pdf")
        defer { page.close() }
        page.model.state.recordMeasurement(MeasurementPoint(floorPlanX: 0.4, floorPlanY: 0.6, rssiUnavailable: true))
        page.model.state.recordMeasurement(
            MeasurementPoint(floorPlanX: 0.6, floorPlanY: 0.6, rssi: -58, ssid: "Test-Network-Name-Of-32-Letters!", channel: 36)
        )
        try await HostedWindow.waitUntil("the survey") { page.window.canvas?.measurementPoints.count == 27 }
        try await HostedWindow.waitUntil("its map") { page.window.canvas?.heatmapCGImage != nil }
        page.savePanel.answer = { saved }

        try page.window.chooseInToolbar("Export PDF")
        try await HostedWindow.waitUntil("the file") { FileManager.default.fileExists(atPath: saved.path) }
        let text = try #require(PDFDocument(url: saved)?.string)
        #expect(text.contains("UITest Weak Corner — WiFi Heatmap Report"))
        #expect(text.contains("Max RSSI: -52 dBm"))
        #expect(text.contains("26 — — — —"))
        #expect(text.contains("27 -58 — Test-Network-Name"))
    }
}

/// Calibrate on the real page: what the sheet, the saved survey and the report say about the plan's size (#1287).
@Suite("Heatmap calibration, on the page (#1287)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct HeatmapCalibrationPageTests {
    private let files = SurveyFixture()

    @Test func twoClicksGiveThePlansRealSizeEverywhere() async throws {
        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let page = try HostedHeatmap(), saved = files.temporaryURL(), report = files.temporaryURL("pdf")
        defer { page.close() }
        try await HostedWindow.waitUntil("the toolbar") { page.window.element("heatmap_button_calibrate") != nil }
        _ = page.window.element("heatmap_button_calibrate")?.perform(NSSelectorFromString("accessibilityPerformPress"))
        try await HostedWindow.waitUntil("calibration") { page.window.canvas?.isCalibrating == true }
        page.window.canvas?.onTap?(.zero)
        page.window.canvas?.onTap?(CGPoint(x: 0.45, y: 0.8))
        try await HostedWindow.waitUntil("the sheet") { page.window.window.attachedSheet != nil }

        try page.window.typeInDialog("7.5", over: "5.0")
        try await HostedWindow.waitUntil("the size in the sheet") { page.window.texts.contains("10.0 × 7.5 m") }
        try page.window.savePictureOfDialog("1287-sheet")
        #expect(page.window.pressReturnInDialog(), "Save Calibration")
        try await HostedWindow.waitUntil("the sheet goes") { page.window.window.attachedSheet == nil }

        page.savePanel.answer = { saved }
        page.window.pressCommand("s")
        try await HostedWindow.waitUntil("the survey's file") { page.savePanel.timesClosed == 1 }
        let plan = try ProjectSaveLoadManager().load(from: saved).floorPlan
        #expect(abs(plan.widthMeters - 10) < 0.001 && abs(plan.heightMeters - 7.5) < 0.001)
        page.savePanel.answer = { report }
        try page.window.chooseInToolbar("Export PDF")
        try await HostedWindow.waitUntil("the report") { FileManager.default.fileExists(atPath: report.path) }
        #expect(PDFDocument(url: report)?.string?.contains("Floor Plan: 10.0 × 7.5 m") == true)
    }
}

/// The page's canvas with a dark plan (#1270).
@MainActor
struct HeatmapDarkPlanCanvasTests {
    @Test func theColourFadesAwayFromAPoint() throws {
        let canvas = HeatmapCanvasNS(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        canvas.floorPlanImageData = NSImage(size: NSSize(width: 400, height: 300), flipped: false) {
            NSColor(white: 0.1, alpha: 1).setFill()
            $0.fill()
            return true
        }.tiffRepresentation
        canvas.heatmapCGImage = HeatmapRenderer(configuration: .init(opacity: 0.7))
            .render(points: [MeasurementPoint(floorPlanX: 0.5, floorPlanY: 0.5, rssi: -58)], visualization: .signalStrength)
        // In sRGB: this Mac's own display colours can hide the fault, so `cacheDisplay` won't do.
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmap = try #require(CGContext(
            data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
            space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: false)
        canvas.draw(canvas.bounds)
        let picture = try NSBitmapImageRep(cgImage: #require(bitmap.makeImage()))
        var (beside, halfFaded) = ([0, 0, 0, 0], [0, 0, 0, 0])
        picture.getPixel(&beside, atX: 432, y: 324)
        picture.getPixel(&halfFaded, atX: 400, y: 367)
        #expect(beside[1] > 100 && halfFaded[1] < beside[1] - 20, "beside the point \(beside), half faded \(halfFaded)")
    }
}

private extension HeatmapCanvasNS {
    func event(_ type: NSEvent.EventType, at spot: CGPoint) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: convert(spot, to: nil), modifierFlags: [], timestamp: 0, windowNumber: window?.windowNumber ?? 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
    }

    /// The text the canvas draws itself: the legend, and what a hover shows.
    var drawnText: String { PDFDocument(data: dataWithPDF(inside: bounds))?.string ?? "" }

    func isRed(at spot: CGPoint) throws -> Bool {
        let bitmap = try #require(bitmapImageRepForCachingDisplay(in: bounds))
        cacheDisplay(in: bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / bounds.width
        let pixel = bitmap.colorAt(x: Int(spot.x * scale), y: Int((bounds.height - spot.y) * scale))?.usingColorSpace(.deviceRGB)
        return try #require(pixel).redComponent > #require(pixel).greenComponent
    }

    /// Whether the 2 pt ring around a point, 10 pt from its middle, has no colour of its own.
    func ringIsGrey(at spot: CGPoint) throws -> Bool {
        let bitmap = try #require(bitmapImageRepForCachingDisplay(in: bounds))
        cacheDisplay(in: bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / bounds.width
        let pixel = bitmap.colorAt(x: Int((spot.x + 10) * scale), y: Int((bounds.height - spot.y) * scale))
        let color = try #require(pixel?.usingColorSpace(.deviceRGB))
        let parts = [color.redComponent, color.greenComponent, color.blueComponent]
        return (parts.max() ?? 1) - (parts.min() ?? 0) < 0.08
    }
}

/// The live signal of a Mac that hasn't joined a network, until the test gives it one.
@MainActor
private final class MockLiveSignal: MacWiFiSignalProviding {
    var rssi = 0
    private(set) var reads = 0
    func currentSignal() -> SignalSnapshot? {
        reads += 1
        return SignalSnapshot(
            rssi: rssi, noiseFloor: nil, snr: nil, ssid: nil, bssid: nil, channel: nil, band: nil, linkSpeed: nil, frequency: nil
        )
    }

    func scanForNearbyAPs() async -> [NearbyAP] { [] }
}

/// Stands in for the save panel: a modal session on an invisible window, so the page keeps running under it.
@MainActor
private final class MockSavePanel {
    /// Where the user saves, or nil to cancel.
    var answer: () -> URL? = { nil }
    private(set) var timesShown = 0
    private(set) var timesClosed = 0
    /// Whether the page put a dialog up again while the panel was open.
    private(set) var wasCovered = false
    /// Whether the page's own work ran while the panel was open. Without it, `wasCovered` says nothing.
    private(set) var pageKeptRunning = false

    func run(over window: HostedWindow) -> URL? {
        timesShown += 1
        let sheets = window.sheetsShown
        let url = answer()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        // Long enough for a dialog to come back: one takes a few turns of the run loop.
        let timer = Timer(timeInterval: 1, repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.stopModal() }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        var isOpen = true
        Task { pageKeptRunning = isOpen }
        _ = NSApp.runModal(for: panel)
        isOpen = false
        panel.close()
        wasCovered = window.sheetsShown > sheets
        timesClosed += 1
        return url
    }
}

/// The real heatmap page, open on the seeded survey, with the file Finder hands over.
@MainActor
private struct HostedHeatmap {
    @Observable final class Finder {
        var url: URL?
        /// Changes to ask the page for a new frame.
        var tick = 0
        @ObservationIgnored var ticksSeen = 0
    }

    private struct Page: View {
        @Bindable var finder: Finder
        let model: WiFiHeatmapViewModel
        let chooseSaveURL: @MainActor (NSSavePanel) -> URL?
        var body: some View {
            WiFiHeatmapView(pendingSurveyURL: $finder.url, viewModel: model, chooseSaveURL: chooseSaveURL)
                .onChange(of: finder.tick) { finder.ticksSeen += 1 }
        }
    }

    let finder = Finder()
    let savePanel = MockSavePanel()
    /// The real on-device model must not run for a test.
    let model: WiFiHeatmapViewModel
    let window: HostedWindow

    init(signal: any MacWiFiSignalProviding = MockNoSignal()) throws {
        model = WiFiHeatmapViewModel(
            heatmapService: signal, insightService: UnavailableInsightService(), seededSurvey: HeatmapAdvisorUITestFixture.project()
        )
        let (container, _) = try DeviceDiscoveryCoordinatorReconcileTests().makeStore()
        HostedPageStores.keep(container)
        let hosted = HostedWindow()
        window = hosted
        window.show(Page(finder: finder, model: model) { [savePanel] _ in savePanel.run(over: hosted) }.modelContainer(container))
    }

    func close() {
        window.close()
    }

    /// Waits for a frame after the one in which the page took Finder's last file. SwiftUI ignores a second file that
    /// comes in the same frame (#911), so every test that sends two waits here in between. A redraw isn't enough:
    /// one frame can hold several. But an `onChange` runs once per frame, so its second run is in a later one.
    func waitForNextFrame() async throws {
        try await HostedWindow.waitUntil("the file is taken") { finder.url == nil }
        let seen = finder.ticksSeen
        try await HostedWindow.waitUntil("a later frame") {
            if finder.ticksSeen < seen + 2 {
                finder.tick += 1
            }
            return finder.ticksSeen >= seen + 2
        }
    }

    /// Deletes a point on the plan. Returns the points left.
    func makeUnsavedChange() async throws -> [MeasurementPoint] {
        try await HostedWindow.waitUntil("the seeded survey") { window.canvas?.measurementPoints.count == 25 }
        let points = try #require(window.canvas?.measurementPoints)
        window.canvas?.onPointDelete?(points[0].id)
        try await HostedWindow.waitUntil("the point goes") { window.canvas?.measurementPoints.count == 24 }
        return Array(points.dropFirst())
    }
}

/// The legend under the map says the chosen map's range, in its colours (#1268).
@Suite("Heatmap legend, on the page (#1268)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct HeatmapLegendPageTests {
    @Test func theLegendHasTheChosenMapsRangeAndColours() async throws {
        let page = try HostedHeatmap()
        defer { page.close() }
        page.model.state.recordMeasurement(MeasurementPoint(
            floorPlanX: 0.5, floorPlanY: 0.5, rssi: -55, noiseFloor: -90, snr: 35, band: .band5GHz, downloadSpeed: 400, latency: 20
        ))
        try await HostedWindow.waitUntil("the map") { page.window.canvas?.heatmapCGImage != nil }
        let canvas = try #require(page.window.canvas)
        // The sidebar's pickers aren't controls a hosted window can press, so the choices are set on the model.
        // The sidebar redraws the map once per choice, so each wait is for that choice's own map.
        let first = canvas.heatmapCGImage
        page.model.colorScheme = .stoplight
        try await HostedWindow.waitUntil("the scheme's map") { canvas.heatmapCGImage !== first }

        let maps: [(map: HeatmapVisualization, labels: [String], lowIsBad: Bool?)] = [
            (.signalToNoise, ["50 dB"], true), (.noiseFloor, ["-100", "-60 dBm"], false),
            (.downloadSpeed, ["500 Mbps"], true), (.latency, ["200 ms"], false), (.frequencyBand, ["2.4 GHz", "6 GHz"], nil),
            (.signalStrength, ["-85", "-25 dBm"], true)
        ]
        for (map, labels, lowIsBad) in maps {
            let previous = canvas.heatmapCGImage
            page.model.selectedVisualization = map
            try await HostedWindow.waitUntil("\(map)'s map") { canvas.heatmapCGImage !== previous }
            page.window.savePicture("1268-\(map.rawValue)")
            #expect(labels.allSatisfy(canvas.drawnText.contains), "\(map)")
            #expect(canvas.drawnText.contains("dBm") == (map.unit == "dBm"), "\(map)")
            if let lowIsBad {
                #expect(try canvas.isRed(at: CGPoint(x: canvas.bounds.midX - 97, y: 20)) == lowIsBad, "\(map) low end")
                #expect(try canvas.isRed(at: CGPoint(x: canvas.bounds.midX + 97, y: 20)) != lowIsBad, "\(map) high end")
            }
        }
    }
}

private extension HostedWindow {
    /// Chooses an item of a toolbar menu, as the toolbar's » menu offers it in a narrow window.
    func chooseInToolbar(_ title: String) throws {
        func menu() -> NSMenu? {
            window.toolbar?.items.lazy.compactMap { $0.menuFormRepresentation?.submenu }.first { $0.indexOfItem(withTitle: title) >= 0 }
        }
        try #require(menu() != nil)
        // From the run loop, as a real click comes.
        RunLoop.main.perform {
            MainActor.assumeIsolated { menu().map { $0.performActionForItem(at: $0.indexOfItem(withTitle: title)) } }
        }
    }

    /// Types over the dialog's text field that says `old`.
    func typeInDialog(_ text: String, over old: String) throws {
        func find(_ view: NSView) -> NSTextField? {
            (view as? NSTextField).flatMap { $0.isEditable && $0.stringValue == old ? $0 : nil } ?? view.subviews.lazy.compactMap(find).first
        }
        let sheet = try #require(window.attachedSheet), field = try #require(sheet.contentView.flatMap(find))
        #expect(sheet.makeFirstResponder(field))
        try #require(field.currentEditor() as? NSTextView).insertText(text, replacementRange: NSRange(location: 0, length: old.utf16.count))
    }

    func savePictureOfDialog(_ name: String) throws {
        let view = try #require(window.attachedSheet?.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(name).png")
        try bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// The question about unsaved work is up.
    var isAsking: Bool { dialogTexts.contains { $0.contains("Save changes to") } }
}
