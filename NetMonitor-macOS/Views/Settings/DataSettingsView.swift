//
//  DataSettingsView.swift
//  NetMonitor
//
//  Data management and export settings.
//

import SwiftUI
import NetMonitorCore
import SwiftData
import UniformTypeIdentifiers
import os

struct DataSettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(DeviceDiscoveryCoordinator.self) private var deviceDiscovery: DeviceDiscoveryCoordinator?
    @Environment(AlertRuleStore.self) private var ruleStore: AlertRuleStore?
    @Environment(MonitoringSession.self) private var monitoringSession: MonitoringSession?
    @AppStorage(HistoryRetention.key) private var historyRetention = HistoryRetention.default.rawValue

    @State private var showClearConfirmation = false
    @State private var clearFailed = false
    @Bindable var status = DataExportStatus.shared
    var storeIsDegraded = NetMonitorApp.storeIsDegraded
    /// Where Clear forgets what is kept outside the store; a test gives its own.
    var defaults: UserDefaults = .standard
    /// The router "Gateway" gets after a Clear; a test gives its own.
    var findRouter: () -> String? = { DefaultTargetsProvider.currentRouter() }
    /// Runs the save panel; a test answers for it.
    var chooseSaveURL: @MainActor (NSSavePanel) -> URL? = { $0.runModal() == .OK ? $0.url : nil }
    var writeExport: @MainActor (ModelContainer, URL) async throws -> Void = { try await DataExporter.export($0, to: $1) }

    var body: some View {
        Form {
            SwiftUI.Section {
                Picker("Keep measurement history", selection: $historyRetention) {
                    ForEach(HistoryRetention.allCases, id: \.self) { retention in
                        Text(retention.rawValue).tag(retention.rawValue)
                    }
                }
                .accessibilityIdentifier("settings_picker_historyRetention")
            } header: {
                Text("History")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Older measurements, monitoring sessions and timeline events will be automatically deleted to save space.")
                    Text("Event history keeps up to the newest \(NetworkEventService.eventCeiling.formatted()) events.")
                        .accessibilityIdentifier("settings_label_eventHistoryCeiling")
                }
            }

            SwiftUI.Section {
                HStack {
                    Button("Export Data to CSV...") {
                        exportData()
                    }
                    .disabled(status.isRunning)
                    .accessibilityIdentifier("settings_button_export")
                    if status.isRunning {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Exporting")
                            .accessibilityIdentifier("settings_progress_export")
                    }
                }

                Button("Clear All Data...", role: .destructive) {
                    showClearConfirmation = true
                }
                .disabled(status.isRunning)
                .accessibilityIdentifier("settings_button_clearData")
            } header: {
                Text("Management")
            }
        }
        .formStyle(.grouped)
        .padding()
        .navigationTitle("Data")
        .alert("Couldn't Export the Data", isPresented: $status.failed) {} message: {
            Text("No file was saved.")
        }
        .alert("Couldn't Clear All Data", isPresented: $clearFailed) {} message: {
            Text("The clear did not finish.")
        }
        .alert("Clear All Data?", isPresented: $showClearConfirmation) {
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("settings_button_cancelClearData")
            Button("Clear", role: .destructive) {
                clearAllData()
            }
            .accessibilityIdentifier("settings_button_confirmClearData")
        } message: {
            Text("This will delete all targets, measurements, and discovered devices. "
                + "The targets the app starts with are added again. This action cannot be undone.")
        }
    }

    private func exportData() {
        guard !storeIsDegraded else {
            status.failed = true
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "netmonitor-export"
        guard let url = chooseSaveURL(panel) else { return }
        status.isRunning = true
        let container = modelContext.container
        Task {
            defer { status.isRunning = false }
            do {
                // The export reads with its own context, which can't see unsaved changes.
                try modelContext.save()
                try await writeExport(container, url)
            } catch {
                let error = error as NSError
                Logger.data.error("Export failed (\(error.domain, privacy: .public) \(error.code))")
                status.failed = true
            }
        }
    }

    private func clearAllData() {
        // The question can be confirmed in one window after an export started in the other.
        guard !status.isRunning else { return }
        // A suggestion pass must not write to the rows deleted below (#449).
        deviceDiscovery?.cancelSuggestions()
        let wasMonitoring = monitoringSession?.isMonitoring == true
        var cleared = false
        // No check may run or record while its target is deleted (#952).
        monitoringSession?.stopMonitoring()
        do {
            // A reading whose save failed is only in the context: the batch delete below misses it, and the next save writes it (#953).
            for case let unsaved as TargetMeasurement in modelContext.insertedModelsArray { modelContext.delete(unsaved) }
            // Delete readings first so a failed Clear cannot strand readings with deleted targets (#953).
            try modelContext.delete(model: TargetMeasurement.self)
            try modelContext.delete(model: NetworkTarget.self)
            ruleStore?.unlinkAllTargets() // The deleted targets' device links go with them (#450).
            // Device rows are deleted only through the group writer (#594).
            try DeviceGroupWriter(context: modelContext).deleteAll()
            try modelContext.delete(model: SessionRecord.self)
            try modelContext.save()
            // Forget remembered devices too, so change detection starts a fresh baseline (#393).
            LegacyDeviceChangeRegistry.clear(defaults: defaults)
            ScanHistory(defaults: defaults).clearAll()
            DeviceSuggestionStore(defaults: defaults).clearAll()
            HealthScoreHistoryStore.shared.clearAll()
            // A store that didn't open still has its targets, and the wait for "Gateway" is theirs.
            if !storeIsDegraded { try DefaultTargetsProvider.addMissing(to: modelContext, defaults: defaults, findRouter: findRouter) }
            cleared = true
        } catch {
            Logger.data.error("Failed to clear data: \(error, privacy: .public)")
            clearFailed = true
        }
        // Also after a failure, which can leave the targets deleted: their results must not be read.
        monitoringSession?.forgetResults()
        // The new targets are checked at once if the deleted ones were (#1180).
        if cleared, wasMonitoring { monitoringSession?.startMonitoring() }
    }
}

#Preview {
    DataSettingsView()
}
