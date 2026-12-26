//
//  GeneralSettingsView.swift
//  NetMonitor
//
//  General application settings.
//

import SwiftUI
import StoreKit
import ServiceManagement
import os

struct GeneralSettingsView: View {
    @AppStorage("netmonitor.general.launchAtLogin") private var launchAtLogin = false
    @AppStorage("netmonitor.general.showInMenuBar") private var showInMenuBar = true
    @AppStorage("netmonitor.general.showInDock") private var showInDock = true

    @State private var showsAcknowledgements = false

    var body: some View {
        Form {
            SwiftUI.Section {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        updateLaunchAtLogin(newValue)
                    }
                    .accessibilityIdentifier("settings_toggle_launchAtLogin")

                Toggle("Show in menu bar", isOn: $showInMenuBar)
                    .accessibilityIdentifier("settings_toggle_showInMenuBar")

                Toggle("Show in Dock", isOn: $showInDock)
                    .accessibilityIdentifier("settings_toggle_showInDock")
            } header: {
                Text("Startup")
            } footer: {
                Text("Configure how NetMonitor starts and where it appears.")
            }

            SwiftUI.Section {
                Button {
                    // Request in-app review (macOS uses no-argument version)
                    SKStoreReviewController.requestReview()
                } label: {
                    HStack {
                        Text("Rate NetMonitor")
                        Spacer()
                        Image(systemName: "star.fill")
                            .foregroundStyle(.yellow)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("general_button_feedback")
            } header: {
                Text("Feedback")
            }

            SwiftUI.Section {
                LabeledContent("Version") {
                    Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Build") {
                    Text(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1")
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button("Rate App") {
                        RateAppService.requestReview()
                    }
                    .accessibilityIdentifier("general_button_about")

                    Button("Write a Review") {
                        RateAppService.openReviewPage()
                    }
                    .accessibilityIdentifier("settings_button_writeReview")
                }

                Button("Acknowledgements…") {
                    showsAcknowledgements = true
                }
                .accessibilityIdentifier("settings_button_acknowledgements")
            } header: {
                Text("About")
            }
        }
        .formStyle(.grouped)
        .padding()
        .navigationTitle("General")
        .sheet(isPresented: $showsAcknowledgements) {
            AcknowledgementsSheet()
        }
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Logger.data.error("Failed to update launch at login: \(error, privacy: .public)")
        }
    }
}

#Preview {
    GeneralSettingsView()
}
