import NetMonitorCore
import PhotosUI
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

// MARK: - WiFiHeatmapView

struct WiFiHeatmapView: View {
    /// A file Finder opened; cleared once handled.
    @Binding var pendingSurveyURL: URL?

    /// Names access points in the heatmap advisor; a renamed device refreshes it.
    @Query private var devices: [LocalDevice]
    @Bindable var viewModel: WiFiHeatmapViewModel
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showImportOptions = false
    @State private var showBlueprintImporter = false
    /// Runs the save panel; a test answers for it.
    var chooseSaveURL: @MainActor (NSSavePanel) -> URL? = { $0.runModal() == .OK ? $0.url : nil }

    var body: some View {
        HSplitView {
            if !viewModel.isSidebarCollapsed {
                HeatmapSidebarView(viewModel: viewModel)
            }
            canvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar { toolbarContent }
        .confirmationDialog("Import Floor Plan", isPresented: $showImportOptions) {
            Button("Choose Image File…") {
                viewModel.showImportSheet = true
            }
            .accessibilityIdentifier("heatmap_button_chooseFile")
            Button("Choose from Photos…") {
                viewModel.showPhotoPicker = true
            }
            .accessibilityIdentifier("heatmap_button_choosePhoto")
            Button("Import Blueprint (.netmonblueprint)…") {
                showBlueprintImporter = true
            }
            .accessibilityIdentifier("heatmap_button_importBlueprint")
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("heatmap_button_dialogCancel")
        }
        .fileImporters(
            showImportSheet: $viewModel.showImportSheet,
            showBlueprintImporter: $showBlueprintImporter,
            onFileImport: { handleImport($0, with: viewModel.importFloorPlan) },
            onBlueprintImport: { handleImport($0, with: viewModel.importBlueprint) }
        )
        .photosPicker(
            isPresented: $viewModel.showPhotoPicker,
            selection: $selectedPhotoItem,
            matching: .images,
            photoLibrary: .shared()
        )
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            Task<Void, Never> {
                await viewModel.importPhoto { try await newItem.loadTransferable(type: Data.self) }
            }
            selectedPhotoItem = nil
        }
        .sheet(isPresented: $viewModel.showCalibrationSheet) {
            CalibrationSheet(viewModel: viewModel)
        }
        .onChange(of: pendingSurveyURL) { _, _ in
            viewModel.openPendingFile(&pendingSurveyURL)
        }
        .onAppear {
            // A file ContentView passed before this view appeared.
            viewModel.openPendingFile(&pendingSurveyURL)
            viewModel.onAppear()
        }
        // Each finished survey state gets advice; measuring or surveying hides it (#455).
        .task(id: HeatmapAdvisorState.Input(
            survey: viewModel.state,
            accessPointNames: HeatmapSurveyStatistics.accessPointNames(devices)
        )) {
            await viewModel.advisor.refresh(.init(
                survey: viewModel.state,
                accessPointNames: HeatmapSurveyStatistics.accessPointNames(devices)
            ))
        }
        .alert("Error", isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: {
                if !$0 {
                    viewModel.errorMessage = nil
                }
            }
        )) {
            Button("OK") { viewModel.errorMessage = nil }
                .accessibilityIdentifier("heatmap_button_dismissError")
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .alert("Save changes to “\(viewModel.surveyProject?.name ?? "")”?", isPresented: isAskingToReplace) {
            Button("Save…") {
                let asked = viewModel.requestNumber
                saveProject()
                // Cancelled. The question comes back after a failed save, and for a file that came meanwhile.
                if viewModel.errorMessage == nil, asked == viewModel.requestNumber { viewModel.answerReplacement(replace: false) }
            }
            .accessibilityIdentifier("heatmap_button_replaceSave")
            Button("Don't Save", role: .destructive) { viewModel.answerReplacement(replace: true) }
                .accessibilityIdentifier("heatmap_button_replaceDiscard")
            Button("Cancel", role: .cancel) { viewModel.answerReplacement(replace: false) }
                .accessibilityIdentifier("heatmap_button_replaceCancel")
        } message: {
            Text("Opening another file replaces this survey. It has changes you haven't saved.")
        }
        .onDisappear { viewModel.onDisappear() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Wi-Fi Heatmap")
        .accessibilityIdentifier("screen_heatmap")
    }

    /// The question waits for the page's own sheets and dialogs, and for the project's save panel (#680).
    private var isAskingToReplace: Binding<Bool> {
        Binding(
            get: {
                viewModel.waitingReplacement != nil && !viewModel.isSaving && viewModel.errorMessage == nil && !viewModel.showCalibrationSheet
                    && !viewModel.showImportSheet && !viewModel.showPhotoPicker && !showImportOptions && !showBlueprintImporter
            },
            set: { _ in } // The buttons answer.
        )
    }

    // MARK: - Canvas

    @ViewBuilder
    private var canvas: some View {
        if viewModel.surveyProject != nil {
                HeatmapCanvasRepresentable(
                    floorPlanImageData: viewModel.surveyProject?.floorPlan.imageData,
                    measurementPoints: viewModel.filteredPoints,
                    calibrationPoints: viewModel.calibrationPoints,
                    isCalibrating: viewModel.isCalibrating,
                    isSurveying: viewModel.isSurveying,
                    isMeasuring: viewModel.isMeasuring,
                    pendingMeasurementLocation: viewModel.pendingMeasurementLocation,
                    heatmapCGImage: viewModel.heatmapCGImage,
                    visualization: viewModel.selectedVisualization,
                    colorScheme: viewModel.colorScheme,
                    overlayOpacity: viewModel.overlayOpacity,
                    coverageThreshold: viewModel.isCoverageThresholdEnabled ? viewModel.coverageThreshold : nil,
                    onTap: { normalizedPoint in
                        if viewModel.isCalibrating {
                            viewModel.addCalibrationPoint(at: normalizedPoint)
                        } else if viewModel.isSurveying {
                            Task<Void, Never> {
                                await viewModel.takeMeasurement(at: normalizedPoint)
                            }
                        }
                    },
                    onPointDelete: { pointId in
                        viewModel.deletePoint(id: pointId)
                    },
                    onHover: { point in
                        viewModel.updateCursorLocation(point)
                    }
                )
            } else {
                emptyState
            }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 20) {
            Image(systemName: "map")
                .font(.system(size: 64))
                .foregroundStyle(MacTheme.Colors.labelTertiary)
            Text("WiFi Heatmap")
                .font(.title2)
            Text("Import a floor plan image to start surveying WiFi coverage")
                .foregroundStyle(MacTheme.Colors.labelSecondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("Import Floor Plan") {
                    showImportOptions = true
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("heatmap_button_import")

                Button("Import Blueprint") {
                    importBlueprint()
                }
                .accessibilityIdentifier("heatmap_button_importBlueprint")

                Button("Open Project") {
                    loadProject()
                }
                .accessibilityIdentifier("heatmap_button_open")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    // MARK: - Toolbar

    // MARK: - File Handling

    private func handleImport(_ result: Result<[URL], Error>, with load: @escaping @MainActor (URL) throws -> Void) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            viewModel.open(url, with: load)
        case .failure(let error):
            viewModel.errorMessage = error.localizedDescription
        }
    }

    private func saveProject() {
        viewModel.isSaving = true
        defer { viewModel.isSaving = false } // After a save, what waited opens in this turn: no point can come in between.
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "netmonsurvey")].compactMap { $0 }
        panel.nameFieldStringValue = viewModel.surveyProject?.name ?? "Survey"
        if let url = chooseSaveURL(panel) {
            do {
                try viewModel.saveProject(to: url, arriving: pendingSurveyURL)
            } catch {
                viewModel.errorMessage = error.localizedDescription
            }
        }
    }

    private func loadProject() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            viewModel.open(url, with: viewModel.openFile)
        }
    }

    private func importBlueprint() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Select a .netmonblueprint file exported from the iOS Room Scanner"
        if panel.runModal() == .OK, let url = panel.url {
            viewModel.open(url, with: viewModel.importBlueprint)
        }
    }

    private func exportImage() {
        guard let data = viewModel.exportPNG(canvasSize: CGSize(width: 800, height: 600)) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "\(viewModel.surveyProject?.name ?? "heatmap")-export"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try data.write(to: url)
            } catch {
                viewModel.errorMessage = error.localizedDescription
            }
        }
    }

    private func exportPDF() {
        guard let pdfData = viewModel.exportPDF() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "\(viewModel.surveyProject?.name ?? "heatmap")-report"
        if let url = chooseSaveURL(panel) {
            do {
                try pdfData.write(to: url)
            } catch {
                viewModel.errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - WiFiHeatmapView Toolbar

extension WiFiHeatmapView {
    var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            // Project name
            if let name = viewModel.surveyProject?.name {
                Text(name)
                    .font(.caption)
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
            }

            // Visualization picker (toolbar)
            if viewModel.surveyProject != nil {
                let pts = viewModel.filteredPoints
                Picker("Viz", selection: $viewModel.selectedVisualization) {
                    ForEach(HeatmapVisualization.allCases, id: \.self) { viz in
                        Text(viz.displayName + (viz.hasData(in: pts) ? "" : " (no data)"))
                            .tag(viz)
                    }
                }
                .frame(width: 140)
                .onChange(of: viewModel.selectedVisualization) { _, _ in
                    if viewModel.isHeatmapGenerated {
                        viewModel.generateHeatmap()
                    }
                }
                .accessibilityIdentifier("heatmap_picker_viz")

                if !pts.isEmpty {
                    Text("\(pts.count) pts")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(MacTheme.Colors.labelSecondary)
                }
            }

            // Point count (fallback for when no project)
            if viewModel.surveyProject == nil, !viewModel.measurementPoints.isEmpty {
                Text("\(viewModel.filteredPoints.count) pts")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
            }

            Divider()

            // Import
            Button {
                showImportOptions = true
            } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }
            .accessibilityIdentifier("heatmap_button_import")

            // Calibrate
            if viewModel.isCalibrating {
                Button {
                    viewModel.cancelCalibration()
                } label: {
                    Label("Cancel Calibration", systemImage: "xmark")
                }
                .accessibilityIdentifier("heatmap_button_cancelCalibrationToolbar")
            } else {
                Button {
                    viewModel.startCalibration()
                } label: {
                    Label("Calibrate", systemImage: "ruler")
                }
                .disabled(viewModel.surveyProject == nil)
                .accessibilityIdentifier("heatmap_button_calibrate")
            }

            // Save
            Button { saveProject() } label: {
                Label("Save", systemImage: "square.and.arrow.up")
            }
            .disabled(viewModel.surveyProject == nil)
            .keyboardShortcut("s", modifiers: .command)
            .accessibilityIdentifier("heatmap_button_save")

            // Open
            Button { loadProject() } label: {
                Label("Open", systemImage: "folder")
            }
            .accessibilityIdentifier("heatmap_button_open")

            // Export
            Menu {
                Button("Export PNG") { exportImage() }
                    .accessibilityIdentifier("heatmap_button_exportPNG")
                Button("Export PDF") { exportPDF() }
                    .accessibilityIdentifier("heatmap_button_exportPDF")
            } label: {
                Label("Export", systemImage: "doc.richtext")
            }
            .disabled(viewModel.surveyProject == nil || viewModel.measurementPoints.isEmpty)
            .accessibilityIdentifier("heatmap_button_export")

            // Undo
            Button {
                viewModel.undo()
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
            }
            .disabled(!viewModel.canUndo)
            .keyboardShortcut("z", modifiers: .command)
            .accessibilityIdentifier("heatmap_button_undo")

            // Sidebar toggle
            Button {
                viewModel.isSidebarCollapsed.toggle()
            } label: {
                Label("Sidebar", systemImage: viewModel.isSidebarCollapsed ? "sidebar.left" : "sidebar.left")
            }
            .accessibilityIdentifier("heatmap_button_sidebar")
        }
    }
}

// MARK: - CalibrationSheet

struct CalibrationSheet: View {
    @Bindable var viewModel: WiFiHeatmapViewModel
    @State private var distanceText: String = "5.0"
    @State private var unit: String = "meters"
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Calibrate Floor Plan Scale")
                .font(.headline)

            Text("Click two points on the floor plan with a known distance between them.")
                .font(.caption)
                .foregroundStyle(MacTheme.Colors.labelSecondary)

            if viewModel.calibrationPoints.count < 2 {
                HStack {
                    Image(systemName: "hand.tap")
                    Text("Click \(2 - viewModel.calibrationPoints.count) more point\(viewModel.calibrationPoints.count == 1 ? "" : "s") on the floor plan")
                }
                .foregroundStyle(.blue)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Known Distance")
                    .font(.subheadline)
                HStack {
                    TextField("Distance", text: $distanceText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                        .accessibilityIdentifier("heatmap_textfield_calibrationDistance")
                    Picker("Unit", selection: $unit) {
                        Text("meters").tag("meters")
                        Text("feet").tag("feet")
                    }
                    .frame(width: 100)
                    .accessibilityIdentifier("heatmap_picker_calibrationUnit")
                }
            }

            if viewModel.calibrationPoints.count == 2 {
                Divider()
                let dist = Double(distanceText) ?? 5.0
                let realDist = unit == "feet" ? dist * 0.3048 : dist
                if let project = viewModel.surveyProject {
                    let metersPerPixel = CalibrationPoint.metersPerPixel(
                        pointA: viewModel.calibrationPoints[0],
                        pointB: viewModel.calibrationPoints[1],
                        knownDistanceMeters: realDist,
                        on: project.floorPlan
                    )
// swiftlint:disable:next identifier_name
                    let w = Double(project.floorPlan.pixelWidth) * metersPerPixel
// swiftlint:disable:next identifier_name
                    let h = Double(project.floorPlan.pixelHeight) * metersPerPixel
                    LabeledContent("Floor plan size:") {
                        Text(String(format: "%.1f × %.1f m", w, h))
                    }
                    .font(.caption)
                }
            }

            Spacer()

            HStack {
                Button("Cancel") {
                    viewModel.cancelCalibration()
                    dismiss()
                }
                .accessibilityIdentifier("heatmap_button_cancelCalibration")
                Spacer()
                Button("Save Calibration") {
                    if let dist = Double(distanceText) {
                        let realDist = unit == "feet" ? dist * 0.3048 : dist
                        viewModel.completeCalibration(withDistance: realDist)
                        dismiss()
                    }
                }
                .disabled(viewModel.calibrationPoints.count < 2 || Double(distanceText) == nil)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("heatmap_button_saveCalibration")
            }
        }
        .padding()
        .frame(width: 340, height: 320)
    }
}

// MARK: - File Importers ViewModifier

private enum HeatmapImportContentTypes {
    static let blueprint: [UTType] = {
        let appSpecificType = UTType("com.netmonitor.blueprint")
        let extensionType = UTType(filenameExtension: "netmonblueprint")

#if DEBUG
        if appSpecificType == nil, extensionType == nil {
            assertionFailure("Unable to resolve blueprint UTType. Falling back to ZIP-only import support.")
        }
#endif

        return [appSpecificType, extensionType, .zip].compactMap { $0 }
    }()
}

private extension View {
    func fileImporters(
        showImportSheet: Binding<Bool>,
        showBlueprintImporter: Binding<Bool>,
        onFileImport: @escaping (Result<[URL], Error>) -> Void,
        onBlueprintImport: @escaping (Result<[URL], Error>) -> Void
    ) -> some View {
        self
            .fileImporter(
                isPresented: showImportSheet,
                allowedContentTypes: [.png, .jpeg, .pdf, .heic],
                allowsMultipleSelection: false
            ) { result in
                onFileImport(result)
            }
            .fileImporter(
                isPresented: showBlueprintImporter,
                allowedContentTypes: HeatmapImportContentTypes.blueprint,
                allowsMultipleSelection: false
            ) { result in
                onBlueprintImport(result)
            }
    }
}
