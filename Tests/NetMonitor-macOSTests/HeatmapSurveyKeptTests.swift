import AppKit
import NetMonitorCore
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// The survey in progress outlives the heatmap page (#708).
@Suite("Heatmap survey kept (#708)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct HeatmapSurveyKeptTests {
    private let files = SurveyFixture()

    /// In the real main window: ⌘3 leaves for Tools, and the WiFi Heatmap card comes back.
    @Test func leavingForAnotherPageAndComingBackKeepsTheSurvey() async throws {
        UITestHeatmapAdvisor.reset(arguments: ["--uitesting", "--seed-heatmap-survey", "--uitest-insight=unavailable"])
        defer { UITestHeatmapAdvisor.reset(arguments: ProcessInfo.processInfo.arguments) }
        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let (container, _) = try DeviceDiscoveryCoordinatorReconcileTests().makeStore()
        HostedPageStores.keep(container)
        // As in the app, only the first model gets the seeded survey.
        var survey: SurveyProject? = SurveyFixture.inProgress
        let heatmap = KeptHeatmap {
            defer { survey = nil }
            return WiFiHeatmapViewModel(heatmapService: MockNoSignal(), insightService: UnavailableInsightService(), seededSurvey: survey)
        }
        let window = HostedWindow()
        defer { window.close() }
        window.show(
            ContentView(heatmap: heatmap)
                .environment(NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [] }))
                .modelContainer(container)
        )
        try await HostedWindow.waitUntil("the survey opens") { window.canvas?.measurementPoints.count == 25 }
        let first = try #require(window.canvas)
        let plan = try #require(first.floorPlanImageData)
        let all = first.measurementPoints
        first.onPointDelete?(all[0].id)
        try await HostedWindow.waitUntil("the deleted point goes") { window.canvas?.measurementPoints.count == 24 }

        window.pressCommand("3")
        try await HostedWindow.waitUntil("Tools opens") { window.canvas == nil && window.element("tools_card_wifi_heatmap") != nil }
        _ = window.element("tools_card_wifi_heatmap")?.perform(NSSelectorFromString("accessibilityPerformPress"))
        // The floor plan, or the start page if the survey is gone.
        try await HostedWindow.waitUntil("the heatmap is back") { window.canvas != nil || window.element("heatmap_button_import") != nil }

        let back = try #require(window.canvas, "the floor plan is still there")
        #expect(back.floorPlanImageData == plan)
        #expect(back.measurementPoints == Array(all.dropFirst()))
        #expect(heatmap.model.isCalibrated && !back.isCalibrating)
        #expect(heatmap.model.surveyProject?.floorPlan.widthMeters == SurveyFixture.inProgress.floorPlan.widthMeters)
        window.pressCommand("z")
        try await HostedWindow.waitUntil("Undo brings the deleted point back") { window.canvas?.measurementPoints.count == 25 }
        #expect(Set(window.canvas?.measurementPoints.map(\.id) ?? []) == Set(all.map(\.id)))
    }

    // MARK: - While another page is open

    @Test func aFileOpenedFromAnotherPageAsksBeforeReplacingTheKeptSurvey() async throws {
        let page = try HeatmapPage(KeptHeatmap { surveyingModel() })
        defer { page.window.close() }
        try await HostedWindow.waitUntil("the survey opens") { page.window.canvas?.measurementPoints.count == 25 }
        let point = try #require(page.window.canvas?.measurementPoints.first)
        page.window.canvas?.onPointDelete?(point.id)
        try await HostedWindow.waitUntil("the point goes") { page.window.canvas?.measurementPoints.count == 24 }

        try await page.leave()
        page.navigation.file = try files.saved()
        page.navigation.isOnHeatmap = true
        try await HostedWindow.waitUntil("the question") { page.window.dialogTexts.contains { $0.contains("Save changes to") } }
        #expect(page.window.pressInDialog("Cancel"))
        try await HostedWindow.waitUntil("the question goes") { page.window.window.attachedSheet == nil }
        #expect(page.window.canvas?.measurementPoints.count == 24)
    }

    @Test func autoCaptureWaitsForThePointerToComeBackToThePlan() async throws {
        let model = surveyingModel()
        let page = try HeatmapPage(KeptHeatmap { model })
        defer { page.window.close() }
        try await startAutoCapture(model, on: page)

        try await page.leave()
        #expect(model.liveCursorLocation == nil)
        try await HostedWindow.waitUntil("the last measurement ends") { !model.isMeasuring }
        let kept = model.measurementPoints.count

        try await page.comeBack()
        #expect(model.isSurveying, "the survey is still running")
        #expect(model.measurementPoints.count == kept, "nothing is measured while the page is away")
        page.window.canvas?.onHover?(CGPoint(x: 0.2, y: 0.2))
        try await HostedWindow.waitUntil("auto-capture goes on") { model.measurementPoints.count > kept }
        #expect(model.measurementPoints.last?.floorPlanX == 0.2)
    }

    @Test func aMeasurementStillRunningOnReturnAddsItsPointAndTheNextTapIsTaken() async throws {
        let wifi = MockHeldWiFi()
        defer { wifi.release() }
        let model = surveyingModel(wifi: wifi)
        let page = try HeatmapPage(KeptHeatmap { model })
        defer { page.window.close() }
        try await startMeasurement(at: CGPoint(x: 0.5, y: 0.4), on: page, wifi: wifi)

        try await page.leave()
        try await page.comeBack()
        #expect(page.window.canvas?.isMeasuring == true, "the page still says it is measuring")
        #expect(page.window.canvas?.measurementPoints.count == 25)
        wifi.holdsReadings = false
        wifi.release()
        try await HostedWindow.waitUntil("the measurement ends") { page.window.canvas?.isMeasuring == false }
        #expect(page.window.canvas?.measurementPoints.count == 26)
        #expect(page.window.canvas?.measurementPoints.last.map { [$0.floorPlanX, $0.floorPlanY] } == [0.5, 0.4])

        page.window.canvas?.onTap?(CGPoint(x: 0.2, y: 0.3))
        try await HostedWindow.waitUntil("the next tap is measured") { page.window.canvas?.measurementPoints.last?.floorPlanX == 0.2 }
    }

    @Test func aMeasurementThatEndsWhileThePageIsAwayIsThereOnReturn() async throws {
        let wifi = MockHeldWiFi()
        defer { wifi.release() }
        let model = surveyingModel(wifi: wifi)
        let page = try HeatmapPage(KeptHeatmap { model })
        defer { page.window.close() }
        try await startMeasurement(at: CGPoint(x: 0.5, y: 0.4), on: page, wifi: wifi)

        try await page.leave()
        wifi.release()
        try await HostedWindow.waitUntil("the measurement ends") { !model.isMeasuring }
        try await page.comeBack()
        #expect(page.window.canvas?.measurementPoints.count == 26)
        #expect(page.window.canvas?.measurementPoints.last.map { [$0.floorPlanX, $0.floorPlanY] } == [0.5, 0.4])
    }

    /// The timer that redraws the pulsing spot would wake the app until it quits (#967).
    @Test func leavingDuringAMeasurementStopsThePulse() async throws {
        let wifi = MockHeldWiFi()
        defer { wifi.release() }
        let model = surveyingModel(wifi: wifi)
        let page = try HeatmapPage(KeptHeatmap { model })
        defer { page.window.close() }
        try await startMeasurement(at: CGPoint(x: 0.5, y: 0.4), on: page, wifi: wifi)
        let canvas = try #require(page.window.canvas)
        let timer = try #require(Mirror(reflecting: canvas).children.first { $0.label == "pulseTimer" }?.value as? Timer)
        defer { timer.invalidate() }
        #expect(timer.isValid)

        try await page.leave()
        try await HostedWindow.waitUntil("the timer stops") { !timer.isValid }
    }

    /// Switching auto-capture on during a survey does nothing until the next Start. Leaving and coming back isn't one.
    @Test func autoCaptureSwitchedOnDuringASurveyDoesNotStartOnReturn() async throws {
        let signal = MockCountedSignal()
        let model = surveyingModel(signal: signal)
        let page = try HeatmapPage(KeptHeatmap { model })
        defer { page.window.close() }
        try await HostedWindow.waitUntil("the survey opens") { page.window.canvas?.isSurveying == true }
        model.isContinuousScan = true

        try await page.leave()
        try await page.comeBack()
        page.window.canvas?.onHover?(CGPoint(x: 0.5, y: 0.5))
        // The live signal is read once a second, and auto-capture would measure every 20 ms.
        let reads = signal.reads
        try await HostedWindow.waitUntil("two more signal reads") { signal.reads > reads + 1 }
        #expect(model.liveCursorLocation == CGPoint(x: 0.5, y: 0.5))
        #expect(model.measurementPoints.count == 25)
    }

    @Test func leavingStopsTheLiveSignalAndComingBackRestartsIt() async throws {
        let signal = MockCountedSignal()
        let model = surveyingModel(signal: signal)
        let page = try HeatmapPage(KeptHeatmap { model })
        defer { page.window.close() }
        try await HostedWindow.waitUntil("the live signal is read") { signal.reads > 0 }
        #expect(isReadingSignal(model) == true)

        try await page.leave()
        try await HostedWindow.waitUntil("the live signal stops") { isReadingSignal(model) == false }

        let reads = signal.reads
        try await page.comeBack()
        try await HostedWindow.waitUntil("the live signal is read again") { signal.reads > reads + 1 }
    }

    // MARK: - Two main windows

    @Test func aChangeInOneWindowDoesNotShowInTheOther() async throws {
        #expect(ContentView().heatmap !== ContentView().heatmap, "each main window makes its own")
        let first = try HeatmapPage(KeptHeatmap { surveyingModel() })
        defer { first.window.close() }
        let second = try HeatmapPage(KeptHeatmap { surveyingModel() })
        defer { second.window.close() }
        for page in [first, second] {
            try await HostedWindow.waitUntil("the survey opens") { page.window.canvas?.measurementPoints.count == 25 }
        }
        let point = try #require(first.window.canvas?.measurementPoints.first)

        first.window.canvas?.onPointDelete?(point.id)
        try await HostedWindow.waitUntil("the point goes") { first.window.canvas?.measurementPoints.count == 24 }
        try await first.leave()
        try await second.leave()
        try await second.comeBack()
        #expect(second.window.canvas?.measurementPoints.count == 25)
        try await first.comeBack()
        #expect(first.window.canvas?.measurementPoints.count == 24)
    }

    /// Whether the model's signal reads are running, or nil if the task isn't found. Nothing on screen says so once the page is gone.
    private func isReadingSignal(_ model: WiFiHeatmapViewModel) -> Bool? {
        Mirror(reflecting: model).children.first { $0.label?.hasSuffix("signalPollTask") == true }
            .map { ($0.value as? Task<Void, Never>) != nil }
    }

    // MARK: - Fixture

    /// A running survey of 25 points that measures every 20 ms once auto-capture is on, on fake Wi-Fi.
    private func surveyingModel(
        wifi: MockHeldWiFi? = nil, signal: any MacWiFiSignalProviding = MockNoSignal()
    ) -> WiFiHeatmapViewModel {
        let model = WiFiHeatmapViewModel(
            heatmapService: signal, insightService: UnavailableInsightService(), seededSurvey: SurveyFixture.inProgress
        )
        let ready = MockHeldWiFi()
        ready.holdsReadings = false
        model.setupEngine(wifiService: wifi ?? ready)
        model.continuousScanInterval = 0.02
        model.startSurvey()
        return model
    }

    /// Taps the plan and returns while the reading is still held and the spot pulses.
    private func startMeasurement(at point: CGPoint, on page: HeatmapPage, wifi: MockHeldWiFi) async throws {
        try await HostedWindow.waitUntil("the survey opens") { page.window.canvas?.isSurveying == true }
        page.window.canvas?.onTap?(point)
        try await HostedWindow.waitUntil("the reading starts") { wifi.isHolding && page.window.canvas?.isMeasuring == true }
    }

    private func startAutoCapture(_ model: WiFiHeatmapViewModel, on page: HeatmapPage) async throws {
        model.isContinuousScan = true
        model.startSurvey()
        try await HostedWindow.waitUntil("the survey opens") { page.window.canvas?.isSurveying == true }
        page.window.canvas?.onHover?(CGPoint(x: 0.5, y: 0.5))
        try await HostedWindow.waitUntil("auto-capture measures") { model.measurementPoints.count > 25 }
    }
}

/// A main window with the real heatmap page and another page to leave for.
@MainActor
private struct HeatmapPage {
    @Observable final class Navigation {
        var isOnHeatmap = true
        var file: URL?
    }

    private struct Pages: View {
        @Bindable var navigation: Navigation
        let heatmap: KeptHeatmap
        var body: some View {
            if navigation.isOnHeatmap {
                WiFiHeatmapView(pendingSurveyURL: $navigation.file, viewModel: heatmap.model)
            } else {
                Text("Another page")
            }
        }
    }

    let navigation = Navigation()
    let window = HostedWindow()

    init(_ heatmap: KeptHeatmap) throws {
        let (container, _) = try DeviceDiscoveryCoordinatorReconcileTests().makeStore()
        HostedPageStores.keep(container)
        window.show(Pages(navigation: navigation, heatmap: heatmap).modelContainer(container))
    }

    func leave() async throws {
        navigation.isOnHeatmap = false
        try await HostedWindow.waitUntil("the heatmap goes") { window.canvas == nil }
    }

    func comeBack() async throws {
        navigation.isOnHeatmap = true
        try await HostedWindow.waitUntil("the heatmap is back") { window.canvas != nil }
    }
}

/// No Wi-Fi signal, and counts how often the page asks for one.
@MainActor
private final class MockCountedSignal: MacWiFiSignalProviding {
    private(set) var reads = 0
    func currentSignal() -> SignalSnapshot? {
        reads += 1
        return nil
    }

    func scanForNearbyAPs() async -> [NearbyAP] { [] }
}
