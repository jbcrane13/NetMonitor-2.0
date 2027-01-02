import AppKit
import Foundation
import NetMonitorCore
import SwiftUI

// MARK: - WiFiHeatmapViewModel

@MainActor
@Observable
final class WiFiHeatmapViewModel {

    // MARK: - Shared State

    let state: HeatmapSurveyState

    // MARK: - Live Signal (macOS-only)

    private(set) var currentSignal: SignalSnapshot?
    private(set) var nearbyAPs: [NearbyAP] = []
    private(set) var isScanning: Bool = false

    // MARK: - Sidebar State (macOS-only)

    enum SidebarMode: String, CaseIterable {
        case survey
        case analyze
    }

    var sidebarMode: SidebarMode = .survey
    var isSidebarCollapsed: Bool = false

    // MARK: - Coverage Threshold (macOS-only)

    var coverageThreshold: Double = -70 // dBm
    var isCoverageThresholdEnabled: Bool = false

    // MARK: - Measurement Mode

    enum MeasurementMode: String, CaseIterable {
        case passive
        case active
    }

    var measurementMode: MeasurementMode = .passive
    var isContinuousScan: Bool = false
    var continuousScanInterval: Double = 3.0
    private(set) var liveCursorLocation: CGPoint?
    private var continuousScanTask: Task<Void, Never>?

    // MARK: - Canvas (macOS-only)

    var heatmapCGImage: CGImage?
    var showImportSheet: Bool = false
    var showPhotoPicker: Bool = false
    var isHeatmapGenerated: Bool = false

    /// The survey as last written, opened or imported.
    private var savedSurvey: SurveyProject?
    /// Opens what the user picked, once they answer for the survey's unsaved work. `file` is nil for a photo.
    private(set) var waitingReplacement: (file: URL?, open: @MainActor () throws -> Void)?
    /// Counts what the user asked to open: the newest wins.
    private(set) var requestNumber = 0
    /// Whether the project's save panel is up. What arrives waits for it, even when nothing is unsaved.
    var isSaving = false { didSet { openIfNothingUnsaved() } }
    /// Counts the surveys shown: a measurement or render that ends under a later one is dropped.
    private var surveyNumber = 0
    /// Counts the renders asked for; `shownRender` is the newest one shown or cleared. An older one is dropped (#999).
    private var renderNumber = 0
    private var shownRender = 0
    /// The heatmap being drawn.
    private(set) var renderTask: Task<Void, Never>?

    // MARK: - Advisor (#455)

    /// The advisor in the Analyze sidebar: key points about the finished survey and the
    /// on-device model's wording of them.
    let advisor: HeatmapAdvisorState

    // MARK: - Services

    private let heatmapService: any MacWiFiSignalProviding
    private var wifiEngine: WiFiMeasurementEngine?
    private var signalPollTask: Task<Void, Never>?
    private let renderer: HeatmapRenderer

    // MARK: - Init

    init(
        heatmapService: any MacWiFiSignalProviding = WiFiHeatmapService(),
        insightService: any InsightServiceProtocol = UITestHeatmapAdvisor.insightService ?? InsightService.shared,
        seededSurvey: SurveyProject? = UITestHeatmapAdvisor.takeSeededSurvey()
    ) {
        self.state = HeatmapSurveyState()
        advisor = HeatmapAdvisorState(service: insightService)
        self.heatmapService = heatmapService
        renderer = HeatmapRenderer()
        setupEngine()
        // A UI test's finished survey opens on the Analyze sidebar, where the advisor shows (#455).
        if let seededSurvey {
            try? replaceSurvey(with: seededSurvey)
            sidebarMode = .analyze
            generateHeatmap()
        }
    }

    func setupEngine(wifiService: any WiFiInfoServiceProtocol = MacWiFiInfoService()) {
        let speedService = SpeedTestService()
        let pingService = PingService()
        wifiEngine = WiFiMeasurementEngine(
            wifiService: wifiService,
            speedTestService: speedService,
            pingService: pingService
        )
    }

    // MARK: - Forwarded State

    var errorMessage: String? {
        get { state.errorMessage }
        set { state.errorMessage = newValue }
    }

    var surveyProject: SurveyProject? {
        get { state.surveyProject }
        set { state.surveyProject = newValue }
    }

    var measurementPoints: [MeasurementPoint] {
        get { state.measurementPoints }
        set { state.setMeasurements(newValue) }
    }

    var isSurveying: Bool {
        get { state.isSurveying }
        set { state.isSurveying = newValue }
    }

    var isMeasuring: Bool {
        get { state.isMeasuring }
        set { state.isMeasuring = newValue }
    }

    var pendingMeasurementLocation: CGPoint? {
        get { state.pendingMeasurementLocation }
        set { state.pendingMeasurementLocation = newValue }
    }

    var isCalibrating: Bool {
        get { state.isCalibrating }
        set { state.isCalibrating = newValue }
    }

    var isCalibrated: Bool {
        get { state.isCalibrated }
        set { state.isCalibrated = newValue }
    }

    var calibrationPoints: [CalibrationPoint] {
        get { state.calibrationPoints }
        set { state.calibrationPoints = newValue }
    }

    var showCalibrationSheet: Bool {
        get { state.showCalibrationSheet }
        set { state.showCalibrationSheet = newValue }
    }

    var selectedVisualization: HeatmapVisualization {
        get { state.selectedVisualization }
        set { state.selectedVisualization = newValue }
    }

    /// macOS legacy name for the shared `selectedColorScheme`.
    var colorScheme: HeatmapColorScheme {
        get { state.selectedColorScheme }
        set { state.selectedColorScheme = newValue }
    }

    /// macOS legacy name for the shared `heatmapOpacity`.
    var overlayOpacity: Double {
        get { state.heatmapOpacity }
        set { state.heatmapOpacity = newValue }
    }

    var selectedAPFilter: String? {
        get { state.selectedAPFilter }
        set { state.selectedAPFilter = newValue }
    }

    var canUndo: Bool { state.canUndo }

    var uniqueBSSIDs: [(bssid: String, ssid: String)] { state.uniqueBSSIDs }

    var filteredPoints: [MeasurementPoint] { state.filteredPoints }

    var averageRSSI: Double? { state.averageRSSI }

    var minRSSI: Int? { state.minRSSI }

    var maxRSSI: Int? { state.maxRSSI }

    // MARK: - Lifecycle

    func onAppear() {
        startSignalPolling()
        if continuousScanTask != nil { startContinuousScanTimer() }
    }

    /// Auto-capture stops, and goes on when the page is back and the pointer is on the plan again.
    func onDisappear() {
        stopSignalPolling()
        continuousScanTask?.cancel()
        liveCursorLocation = nil
    }

    // MARK: - Signal Polling

    func startSignalPolling() {
        guard signalPollTask == nil else { return }
        signalPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let signal = self.heatmapService.currentSignal()
                self.currentSignal = signal?.rssi == 0 ? nil : signal // 0: no network joined (#1236).
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stopSignalPolling() {
        signalPollTask?.cancel()
        signalPollTask = nil
    }

    // MARK: - Nearby AP Scan

    func refreshNearbyAPs() {
        guard !isScanning else { return }
        isScanning = true
        let service = heatmapService
        Task { [weak self] in
            let aps = await service.scanForNearbyAPs()
            self?.nearbyAPs = aps
            self?.isScanning = false
        }
    }

    // MARK: - Survey Control

    func startSurvey() {
        guard state.surveyProject != nil, state.isCalibrated else { return }
        state.isSurveying = true
        sidebarMode = .survey
        clearHeatmap()
        if isContinuousScan {
            startContinuousScanTimer()
        }
    }

    func stopSurvey() {
        state.isSurveying = false
        stopContinuousScanTimer()
        generateHeatmap()
    }

    private func startContinuousScanTimer() {
        continuousScanTask?.cancel()
        continuousScanTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                try? await Task.sleep(for: .seconds(self.continuousScanInterval))
                if Task.isCancelled {
                    return
                }
                guard self.isSurveying, let loc = self.liveCursorLocation else { continue }
                await self.takeMeasurement(at: loc)
            }
        }
    }

    private func stopContinuousScanTimer() {
        continuousScanTask?.cancel()
        continuousScanTask = nil
    }

    func updateCursorLocation(_ point: CGPoint) {
        liveCursorLocation = point
    }

    // MARK: - Measurement

    func takeMeasurement(at normalizedPoint: CGPoint) async {
        guard state.surveyProject != nil, !state.isMeasuring else { return }
        let measured = surveyNumber
        state.isMeasuring = true
        state.pendingMeasurementLocation = normalizedPoint
        defer {
            state.isMeasuring = false
            state.pendingMeasurementLocation = nil
        }

        let point: MeasurementPoint
        if measurementMode == .active {
            point = await wifiEngine?.takeActiveMeasurement(
                at: normalizedPoint.x,
                floorPlanY: normalizedPoint.y
            ) ?? MeasurementPoint(floorPlanX: normalizedPoint.x, floorPlanY: normalizedPoint.y, rssiUnavailable: true)
        } else {
            point = await wifiEngine?.takeMeasurement(
                at: normalizedPoint.x,
                floorPlanY: normalizedPoint.y
            ) ?? MeasurementPoint(floorPlanX: normalizedPoint.x, floorPlanY: normalizedPoint.y, rssiUnavailable: true)
        }

        guard measured == surveyNumber else { return }
        state.recordMeasurement(point)
    }

    // MARK: - Heatmap Generation

    func generateHeatmap() {
        let pointsToRender = state.filteredPoints
        guard !pointsToRender.isEmpty else {
            clearHeatmap()
            return
        }

        let config = HeatmapRenderer.Configuration(opacity: state.heatmapOpacity)
        let localRenderer = HeatmapRenderer(configuration: config)
        let visualization = state.selectedVisualization
        let scheme = state.selectedColorScheme
        let rendered = surveyNumber
        renderNumber += 1
        let number = renderNumber

        renderTask = Task.detached {
            let image = localRenderer.render(
                points: pointsToRender,
                visualization: visualization,
                colorScheme: scheme
            )
            await MainActor.run { [weak self] in
                guard let self, surveyNumber == rendered, number > shownRender else { return }
                shownRender = number
                heatmapCGImage = image
                isHeatmapGenerated = true
            }
        }
    }

    // MARK: - Floor Plan Import

    func importFloorPlan(from url: URL) throws {
        let imageData = try Data(contentsOf: url)
        guard let image = NSImage(data: imageData),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw HeatmapError.invalidImage
        }

        let floorPlan = FloorPlan(
            imageData: imageData,
            widthMeters: 10.0,
            heightMeters: 10.0,
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height,
            origin: .imported
        )

        let project = SurveyProject(
            name: url.deletingPathExtension().lastPathComponent,
            floorPlan: floorPlan
        )
        try replaceSurvey(with: project)
    }

    func importFloorPlan(imageData: Data, name: String) throws {
        guard let image = NSImage(data: imageData),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw HeatmapError.invalidImage
        }

        let floorPlan = FloorPlan(
            imageData: imageData,
            widthMeters: 10.0,
            heightMeters: 10.0,
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height,
            origin: .imported
        )

        let project = SurveyProject(name: name, floorPlan: floorPlan)
        try replaceSurvey(with: project)
    }

    // MARK: - Blueprint Import

    func importBlueprint(from url: URL) throws {
        let manager = BlueprintSaveLoadManager()
        let blueprint = try manager.load(from: url)

        guard let floor = blueprint.floors.first else {
            throw HeatmapError.noFloorPlan
        }

        // Convert blueprint floor to a FloorPlan (pre-calibrated, no manual calibration needed)
        let floorPlan = BlueprintSaveLoadManager.floorPlanFromBlueprint(floor)

        let project = SurveyProject(
            name: blueprint.name,
            floorPlan: floorPlan,
            metadata: SurveyMetadata(
                buildingName: blueprint.metadata.buildingName,
                floorNumber: floor.label,
                notes: blueprint.metadata.notes
            )
        )

        // floorPlanFromBlueprint doesn't stamp calibrationPoints onto the
        // FloorPlan, so state.setProject would treat this as needing
        // calibration. Force the calibrated path explicitly.
        try replaceSurvey(with: project)
        state.isCalibrated = true
        state.isCalibrating = false
    }

    // MARK: - Calibration

    func startCalibration() {
        state.startCalibration()
    }

    func cancelCalibration() {
        state.cancelCalibration()
    }

    func addCalibrationPoint(at normalizedPoint: CGPoint) {
        state.addCalibrationPoint(at: normalizedPoint)
    }

    func completeCalibration(withDistance distance: Double) {
        state.completeCalibration(withDistance: distance)
    }

    // MARK: - Undo / Point Management

    func undo() {
        state.undo()
        if isHeatmapGenerated || renderNumber > shownRender { // Shown, or being drawn (#1028).
            generateHeatmap()
        }
    }

    func deletePoint(id: UUID) {
        state.deleteMeasurement(id: id)
        if isHeatmapGenerated || renderNumber > shownRender { // Shown, or being drawn (#1028).
            generateHeatmap()
        }
    }

    func clearMeasurements() {
        state.clearMeasurements()
        clearHeatmap()
    }

    // MARK: - Project Save/Load

    func saveProject(to url: URL, arriving: URL? = nil) throws {
        guard let project = currentSurvey else { return }
        let opening = [waitingReplacement?.file, arriving].compactMap { $0?.resolvingSymlinksInPath().path }
        if opening.contains(where: { $0.caseInsensitiveCompare(url.resolvingSymlinksInPath().path) == .orderedSame }) {
            throw HeatmapError.savingOverFileBeingOpened
        }
        let manager = ProjectSaveLoadManager()
        try manager.save(project: project, to: url)
        savedSurvey = project
    }

    func loadProject(from url: URL) throws {
        let manager = ProjectSaveLoadManager()
        let project = try manager.load(from: url)
        try replaceSurvey(with: project)
        if !state.measurementPoints.isEmpty {
            generateHeatmap()
        }
    }
}

// MARK: - Opening files from Finder (#553)

extension WiFiHeatmapViewModel {
    /// Opens a file handed over by Finder or AirDrop: a blueprint imports as a new
    /// survey, anything else is a saved survey (#553).
    func openFile(from url: URL) throws {
        if url.pathExtension == "netmonblueprint" {
            try importBlueprint(from: url)
        } else {
            try loadProject(from: url)
        }
    }

    /// Opens the file Finder handed over and clears it, so the same file opened again is handled
    /// again and coming back to the heatmap doesn't reload it (#553).
    func openPendingFile(_ pending: inout URL?) {
        guard let url = pending else { return }
        pending = nil
        open(url, with: openFile)
    }
}

// MARK: - Replacing the survey (#680)

extension WiFiHeatmapViewModel {
    private var currentSurvey: SurveyProject? {
        var survey = state.surveyProject
        survey?.measurementPoints = state.measurementPoints
        return survey
    }

    /// Whether the survey differs from its file, or from the floor plan it started as.
    var hasUnsavedChanges: Bool { currentSurvey != savedSurvey }

    /// Opens `url` in place of the survey. The file is read only then, so it may have gone by the answer.
    func open(_ url: URL, with load: @escaping @MainActor (URL) throws -> Void) {
        replaceAfterAsking(file: url) {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            try load(url)
        }
    }

    /// A photo loads slowly. It counts as asked for when picked, so anything asked for since wins.
    func importPhoto(_ load: @MainActor () async throws -> Data?) async {
        requestNumber += 1
        let picked = requestNumber
        waitingReplacement = nil
        guard let data = try? await load(), picked == requestNumber else { return }
        replaceAfterAsking { try self.importFloorPlan(imageData: data, name: "Photo Import") }
    }

    /// Runs `replacement` now, or after the user's answer when the survey has unsaved work.
    private func replaceAfterAsking(file: URL? = nil, _ replacement: @escaping @MainActor () throws -> Void) {
        requestNumber += 1
        waitingReplacement = (file, replacement)
        openIfNothingUnsaved()
    }

    private func openIfNothingUnsaved() {
        if !isSaving, errorMessage == nil, !hasUnsavedChanges { answerReplacement(replace: true) }
    }

    /// A replacement that fails to load reports the error and leaves the survey alone.
    func answerReplacement(replace: Bool) {
        let replacement = waitingReplacement?.open
        waitingReplacement = nil
        guard replace else { return }
        do {
            try replacement?()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// A render still running can't bring the map back.
    private func clearHeatmap() {
        shownRender = renderNumber
        heatmapCGImage = nil
        isHeatmapGenerated = false
    }

    private func replaceSurvey(with project: SurveyProject) throws {
        guard NSImage(data: project.floorPlan.imageData)?.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil
        else { throw HeatmapError.invalidImage }
        surveyNumber += 1
        // Not `stopSurvey()`, which renders the old survey's heatmap.
        state.isSurveying = false
        stopContinuousScanTimer()
        state.pendingMeasurementLocation = nil
        state.setProject(project)
        savedSurvey = project
        clearHeatmap()
    }
}

// MARK: - AP Filter

extension WiFiHeatmapViewModel {
    var selectedUnmeasuredAP: (bssid: String, ssid: String)? {
        guard let bssid = selectedAPFilter, !uniqueBSSIDs.contains(where: { $0.bssid == bssid }) else { return nil }
        let ssid = nearbyAPs.first { $0.bssid == bssid }?.ssid ?? bssid
        return (bssid, ssid)
    }

    var showsNoAPMeasurements: Bool {
        surveyProject != nil && selectedAPFilter != nil && filteredPoints.isEmpty
    }
}

// MARK: - HeatmapError

enum HeatmapError: Error, LocalizedError {
    case invalidImage
    case noFloorPlan
    case saveFailed
    case savingOverFileBeingOpened

    var errorDescription: String? {
        switch self {
        case .invalidImage: "Invalid image format"
        case .noFloorPlan: "No floor plan loaded"
        case .saveFailed: "Failed to save project"
        case .savingOverFileBeingOpened: "That's the file you're opening. Save this survey under another name."
        }
    }
}
