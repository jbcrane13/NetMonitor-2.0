import SwiftUI
import SwiftData
import NetMonitorCore
import os

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(DevicePresenceModel.self) private var presenceModel: DevicePresenceModel?
    @State private var viewModel = SettingsViewModel()
    // Observe ThemeManager so accent color changes re-render this view
    private var themeManager = ThemeManager.shared
    @State private var showingClearHistoryAlert = false
    @State private var showingClearCacheAlert = false
    @State private var showingExportSheet = false
    @State private var showingExportError = false
    @State private var exportFileURL: URL?
    /// True while the PDF report, and its model-written summary, are being prepared.
    @State private var isPreparingReport = false
    /// UI tests only: the exported report's first page, which the share sheet doesn't show.
    @State private var uiTestReportPreview: (image: UIImage, text: String, pageCount: Int)?
    // periphery:ignore
    @State private var showingPDFExport = false
    @State private var showingPairingSheet = false
    /// The Port Scanner a described port-scan preset opens (#450).
    @State private var plainRulePortScan: PortScanRequest?
    @State private var highLatencyAlertEnabled =
        (UserDefaults.standard.object(forKey: AppSettings.Keys.highLatencyAlertEnabled) as? Bool) ?? false
    @State var connectionService = MacConnectionService.shared
    @AppStorage(ScheduledSpeedTestRunner.intervalKey) private var speedTestScheduleHours = 0
    @AppStorage(ScheduledSpeedTestRunner.allowMeteredKey) private var speedTestAllowMetered = false

    var body: some View {
        VStack(spacing: 0) {
        List {
            // MARK: - Mac Companion Section
            ConnectionSettingsSection(
                connectionService: connectionService,
                showPairingSheet: $showingPairingSheet,
                onDisconnect: {
                    connectionService.disconnect()
                }
            )
            // "Use your Mac for on-device AI" (#457).
            Section {
                MacInsightSettingsRow(routed: PhoneInsight.routed)
                // "Let your Mac read what you type and your device details" (#586).
                MacReadingSettingsRow(mac: PhoneModel.linkClient, consent: PhoneModel.consent)
            }

            // MARK: - Network Tools Section
            Section {
                HStack {
                    Text("Ping Count")
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Spacer()
                    Stepper("\(viewModel.defaultPingCount)",
                            value: $viewModel.defaultPingCount,
                            in: 1...50)
                        .foregroundStyle(Theme.Colors.accent)
                }
                .accessibilityIdentifier("settings_stepper_pingCount")

                HStack {
                    Text("Ping Timeout")
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Spacer()
                    Stepper("\(Int(viewModel.pingTimeout))s",
                            value: $viewModel.pingTimeout,
                            in: 1...30,
                            step: 1)
                        .foregroundStyle(Theme.Colors.accent)
                }
                .accessibilityIdentifier("settings_stepper_pingTimeout")

                HStack {
                    Text("Port Scan Timeout")
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Spacer()
                    Stepper(String(format: "%.1fs", viewModel.portScanTimeout),
                            value: $viewModel.portScanTimeout,
                            in: 0.5...10.0,
                            step: 0.5)
                        .foregroundStyle(Theme.Colors.accent)
                }
                .accessibilityIdentifier("settings_stepper_portScanTimeout")

                VStack(alignment: .leading, spacing: 8) {
                    Text("DNS Server")
                        .foregroundStyle(Theme.Colors.textPrimary)
                    TextField("Leave empty for system DNS", text: $viewModel.dnsServer)
                        .textFieldStyle(.roundedBorder)
                        .foregroundStyle(Theme.Colors.textPrimary)
                        .accessibilityIdentifier("settings_textfield_dnsServer")
                }
            } header: {
                Text("Network Tools")
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            .listRowBackground(Theme.Colors.glassBackground)

            // MARK: - UniFi Section
            UniFiSettingsSection()

            // MARK: - Monitoring Settings Section
            Section {
                Picker("Auto-Refresh Interval", selection: $viewModel.autoRefreshInterval) {
                    Text("30 seconds").tag(30)
                    Text("1 minute").tag(60)
                    Text("5 minutes").tag(300)
                    Text("15 minutes").tag(900)
                    Text("Manual").tag(0)
                }
                .foregroundStyle(Theme.Colors.textPrimary)
                .accessibilityIdentifier("settings_picker_autoRefreshInterval")

                Toggle(isOn: $viewModel.backgroundRefreshEnabled) {
                    Text("Background Refresh")
                        .foregroundStyle(Theme.Colors.textPrimary)
                }
                .tint(Theme.Colors.accent)
                .accessibilityIdentifier("settings_toggle_backgroundRefresh")
            } header: {
                Text("Monitoring")
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            .listRowBackground(Theme.Colors.glassBackground)

            // MARK: - Monitoring Targets and "Describe a rule…" (#450)
            PlainRuleSettingsSection(openPortScan: $plainRulePortScan)

            // MARK: - Notification Settings Section
            Section {
                Toggle(isOn: $highLatencyAlertEnabled) {
                    Text("High Latency Alerts")
                        .foregroundStyle(Theme.Colors.textPrimary)
                }
                .tint(Theme.Colors.accent)
                .accessibilityIdentifier("settings_toggle_highLatencyAlert")

                if highLatencyAlertEnabled {
                    HStack {
                        Text("Threshold")
                            .foregroundStyle(Theme.Colors.textPrimary)
                        Spacer()
                        Stepper("\(viewModel.highLatencyThreshold)ms",
                                value: $viewModel.highLatencyThreshold,
                                in: 50...500,
                                step: 50)
                            .foregroundStyle(Theme.Colors.accent)
                            .accessibilityIdentifier("settings_stepper_highLatencyThresholdControl")
                    }
                    .accessibilityIdentifier("settings_stepper_highLatencyThreshold")
                }
            } header: {
                Text("Notifications")
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            .listRowBackground(Theme.Colors.glassBackground)

            // MARK: - Scheduled Speed Test Section (#398)
            Section {
                Picker(selection: $speedTestScheduleHours) {
                    ForEach(ScheduledSpeedTestRunner.intervalOptions, id: \.self) { hours in
                        Text(hours == 0 ? "Off" : (hours == 1 ? "Every hour" : "Every \(hours) hours")).tag(hours)
                    }
                } label: {
                    Text("Scheduled Test")
                        .foregroundStyle(Theme.Colors.textPrimary)
                }
                .accessibilityIdentifier("settings_picker_speedTestSchedule")

                Toggle(isOn: $speedTestAllowMetered) {
                    Text("Allow on Cellular or Hotspot")
                        .foregroundStyle(Theme.Colors.textPrimary)
                }
                .tint(Theme.Colors.accent)
                .disabled(speedTestScheduleHours == 0)
                .accessibilityIdentifier("settings_toggle_speedTestAllowMetered")
            } header: {
                Text("Speed Test")
                    .foregroundStyle(Theme.Colors.textSecondary)
            } footer: {
                Text(
                    "Runs while NetMonitor is open. Scheduled tests skip cellular, hotspots and Low Data Mode unless allowed. "
                        + "Results show as a 7-day trend in the Speed Test tool."
                )
                    .foregroundStyle(Theme.Colors.textTertiary)
            }
            .listRowBackground(Theme.Colors.glassBackground)

            // MARK: - Automation Section
            Section {
                NavigationLink {
                    GeoFenceSettingsView()
                } label: {
                    Label("GeoFence", systemImage: "location.circle")
                        .foregroundStyle(Theme.Colors.textPrimary)
                }
                .accessibilityIdentifier("settings_link_geoFence")
            } header: {
                Text("Automation")
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            .listRowBackground(Theme.Colors.glassBackground)

            // MARK: - Appearance Section
            Section {
                Picker("Accent Color", selection: $viewModel.selectedAccentColor) {
                    Text("Cyan").tag("cyan")
                    Text("Blue").tag("blue")
                    Text("Green").tag("green")
                    Text("Purple").tag("purple")
                    Text("Orange").tag("orange")
                }
                .foregroundStyle(Theme.Colors.textPrimary)
                .accessibilityIdentifier("settings_picker_accentColor")
            } header: {
                Text("Appearance")
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            .listRowBackground(Theme.Colors.glassBackground)

            dataExportSection

            dataPrivacySection

            // MARK: - About Section
            Section {
                HStack {
                    Text("App Version")
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Spacer()
                    Text(viewModel.appVersion)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .monospacedDigit()
                }
                .accessibilityIdentifier("settings_row_appVersion")

                HStack {
                    Text("Build Number")
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Spacer()
                    Text(viewModel.buildNumber)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .monospacedDigit()
                }
                .accessibilityIdentifier("settings_row_buildNumber")

                HStack {
                    Text("iOS Version")
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Spacer()
                    Text(viewModel.iosVersion)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .monospacedDigit()
                }
                .accessibilityIdentifier("settings_row_iosVersion")

                NavigationLink {
                    AcknowledgementsView()
                } label: {
                    Text("Acknowledgements")
                        .foregroundStyle(Theme.Colors.textPrimary)
                }
                .accessibilityIdentifier("settings_link_acknowledgements")

                Link(destination: URL(string: "mailto:support@netmonitor.app")!) {
                    HStack {
                        Text("Contact Support")
                            .foregroundStyle(Theme.Colors.textPrimary)
                        Spacer()
                        Image(systemName: "envelope")
                            .foregroundStyle(Theme.Colors.accent)
                    }
                }
                .accessibilityIdentifier("settings_link_support")

                Button {
                    RateAppService.requestReview()
                } label: {
                    HStack {
                        Text("Rate NetMonitor")
                            .foregroundStyle(Theme.Colors.textPrimary)
                        Spacer()
                        Image(systemName: "star.fill")
                            .foregroundStyle(Theme.Colors.accent)
                    }
                }
                .accessibilityIdentifier("settings_button_rateApp")
            } header: {
                Text("About")
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            .listRowBackground(Theme.Colors.glassBackground)
        }
        .scrollContentBackground(.hidden)
        .themedBackground()
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .alert("Clear History", isPresented: $showingClearHistoryAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                viewModel.clearAllHistory(modelContext: modelContext)
            }
        } message: {
            Text("This will permanently delete all tool results and speed test history. This action cannot be undone.")
        }
        .alert("Clear All Cached Data", isPresented: $showingClearCacheAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Clear All", role: .destructive) {
                Task { await viewModel.clearAllCachedData(modelContext: modelContext) }
            }
        } message: {
            Text(
                "This will delete all stored data including tool results, speed tests, discovered devices, monitoring targets, "
                    + "and file caches. This action cannot be undone."
            )
        }
        .alert("Couldn't create export file", isPresented: $showingExportError) {}
        .sheet(isPresented: $showingExportSheet) { [exportFileURL] in
            if let url = exportFileURL {
                ShareSheet(activityItems: [url])
            }
        }
        .sheet(isPresented: $showingPairingSheet) {
            MacPairingView()
        }
        .sheet(item: $plainRulePortScan) { request in
            PlainRulePortScanSheet(request: request) { plainRulePortScan = nil }
        }
        .onAppear {
            highLatencyAlertEnabled = viewModel.highLatencyAlertEnabled
        }
        .onChange(of: highLatencyAlertEnabled) {
            viewModel.highLatencyAlertEnabled = highLatencyAlertEnabled
        }
        .onChange(of: viewModel.highLatencyAlertEnabled) {
            highLatencyAlertEnabled = viewModel.highLatencyAlertEnabled
        }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("screen_settings")
    }

}

extension SettingsView {
    private func exportFullReportAsPDF() async throws {
        guard !isPreparingReport else { return }
        isPreparingReport = true
        defer { isPreparingReport = false }
        let devices = try modelContext.fetch(FetchDescriptor<LocalDevice>())
        let toolResults = try modelContext.fetch(FetchDescriptor<ToolResult>())
        let speedTestResults = try modelContext.fetch(FetchDescriptor<SpeedTestResult>())
        guard let data = await DataExportService.exportFullReportAsPDF(
            devices: devices,
            toolResults: toolResults,
            speedTests: speedTestResults,
            insightService: UITestBootstrap.insightService ?? PhoneInsight.shared,
            presence: presenceModel?.snapshot ?? DevicePresenceModel.noScans
        ),
        let url = DataExportService.writeToTempFile(data: data, name: "netmonitor-report", ext: "pdf") else { return reportExportFailure() }
        uiTestReportPreview = UITestBootstrap.reportPreview(of: data)
        exportFileURL = url
        showingExportSheet = true
    }

    static func exportData(
        option: ExportOption, format: DataExportService.ExportFormat, in context: ModelContext
    ) throws -> (Data?, String) {
        let data: Data?
        let name: String

        switch option {
        case .toolResults:
            let toolResults = try context.fetch(FetchDescriptor<ToolResult>())
            data = DataExportService.exportToolResults(toolResults, format: format)
            name = "netmonitor-tool-results"
        case .speedTests:
            let speedTestResults = try context.fetch(FetchDescriptor<SpeedTestResult>())
            data = DataExportService.exportSpeedTests(speedTestResults, format: format)
            name = "netmonitor-speed-tests"
        case .devices:
            let devices = try context.fetch(FetchDescriptor<LocalDevice>())
            data = DataExportService.exportDevices(devices, format: format)
            name = "netmonitor-devices"
        }

        return (data, name)
    }

    private func exportData(option: ExportOption, format: DataExportService.ExportFormat) throws {
        let (data, name) = try Self.exportData(option: option, format: format, in: modelContext)
        guard let data,
              let url = DataExportService.writeToTempFile(data: data, name: name, ext: format.fileExtension)
        else { return reportExportFailure() }

        exportFileURL = url
        showingExportSheet = true
    }

    private func reportExportFailure(_ error: Error = CocoaError(.fileWriteUnknown)) {
        let error = error as NSError
        Logger.data.error("Export failed (\(error.domain, privacy: .public) \(error.code))")
        showingExportError = true
    }
}

// MARK: - Data sections

// Kept out of the struct body to stay under SwiftLint's type_body_length.
extension SettingsView {
    // MARK: Data Export

    var dataExportSection: some View {
        Section {
            ForEach(ExportOption.allCases) { option in
                Menu {
                    Button("Export as JSON") {
                        do { try exportData(option: option, format: .json) } catch { reportExportFailure(error) }
                    }
                    .accessibilityIdentifier("settings_button_exportJSON_\(option.rawValue)")
                    Button("Export as CSV") {
                        do { try exportData(option: option, format: .csv) } catch { reportExportFailure(error) }
                    }
                    .accessibilityIdentifier("settings_button_exportCSV_\(option.rawValue)")
                } label: {
                    HStack {
                        Label(option.label, systemImage: option.icon)
                            .foregroundStyle(Theme.Colors.textPrimary)
                        Spacer()
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(Theme.Colors.accent)
                    }
                }
                .accessibilityIdentifier("settings_button_export\(option.rawValue)")
            }

            Button {
                Task {
                    do { try await exportFullReportAsPDF() } catch { reportExportFailure(error) }
                }
            } label: {
                HStack {
                    Label("Export Full Report as PDF", systemImage: "arrow.up.doc.fill")
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Spacer()
                    Text("PDF")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.Colors.textStrong)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Theme.Colors.error.opacity(0.8))
                        .clipShape(Capsule())
                }
            }
            .disabled(isPreparingReport)
            .accessibilityIdentifier("export_button_pdf")

            if isPreparingReport {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Preparing report…")
                        .font(.caption)
                        .foregroundStyle(Theme.Colors.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings_progress_exportReport")
            }

            if let preview = uiTestReportPreview {
                Image(uiImage: preview.image)
                    .resizable()
                    .scaledToFit()
                    .accessibilityElement()
                    .accessibilityLabel(Text(preview.text))
                    .accessibilityValue(Text("\(preview.pageCount) pages"))
                    .accessibilityIdentifier("settings_debug_reportFirstPage")
            }
        } header: {
            Text("Data Export")
                .foregroundStyle(Theme.Colors.textSecondary)
        }
        .listRowBackground(Theme.Colors.glassBackground)
    }

    // MARK: Data & Privacy

    var dataPrivacySection: some View {
        Section {
            Picker("Data Retention", selection: $viewModel.dataRetentionDays) {
                Text("7 days").tag(7)
                Text("14 days").tag(14)
                Text("30 days").tag(30)
                Text("90 days").tag(90)
            }
            .foregroundStyle(Theme.Colors.textPrimary)
            .accessibilityIdentifier("settings_picker_dataRetention")

            Toggle(isOn: $viewModel.showDetailedResults) {
                Text("Show Detailed Results")
                    .foregroundStyle(Theme.Colors.textPrimary)
            }
            .tint(Theme.Colors.accent)
            .accessibilityIdentifier("settings_toggle_showDetailedResults")

            Button {
                showingClearHistoryAlert = true
            } label: {
                HStack {
                    Text("Clear History")
                        .foregroundStyle(Theme.Colors.error)
                    Spacer()
                    Image(systemName: "trash")
                        .foregroundStyle(Theme.Colors.error)
                }
            }
            // The report holds these records while the model writes its summary (#495 review).
            .disabled(isPreparingReport)
            .accessibilityIdentifier("settings_button_clearHistory")

            Button {
                showingClearCacheAlert = true
            } label: {
                HStack {
                    Text("Clear All Cached Data")
                        .foregroundStyle(Theme.Colors.error)
                    Spacer()
                    Text(viewModel.cacheSize)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .font(.caption)
                    Image(systemName: "xmark.bin")
                        .foregroundStyle(Theme.Colors.error)
                }
            }
            .disabled(isPreparingReport)
            .accessibilityIdentifier("settings_button_clearCache")
        } header: {
            Text("Data & Privacy")
                .foregroundStyle(Theme.Colors.textSecondary)
        } footer: {
            Text("Event history keeps up to the newest \(NetworkEventService.eventCeiling.formatted()) events.")
                .foregroundStyle(Theme.Colors.textSecondary)
                .accessibilityIdentifier("settings_label_eventHistoryCeiling")
        }
        .listRowBackground(Theme.Colors.glassBackground)
    }
}

enum ExportOption: String, CaseIterable, Identifiable {
    case toolResults
    case speedTests
    case devices

    var id: String { rawValue }

    var label: String {
        switch self {
        case .toolResults: "Tool Results"
        case .speedTests: "Speed Tests"
        case .devices: "Devices"
        }
    }

    var icon: String {
        switch self {
        case .toolResults: "wrench"
        case .speedTests: "speedometer"
        case .devices: "desktopcomputer"
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

#Preview {
    NavigationStack {
        SettingsView()
            .modelContainer(for: [
                PairedMac.self,
                LocalDevice.self,
                MonitoringTarget.self,
                ToolResult.self,
                SpeedTestResult.self
            ])
    }
}
