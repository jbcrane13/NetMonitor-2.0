//
//  DNSLookupToolView.swift
//  NetMonitor
//
//  DNS lookup tool using /usr/bin/dig.
//

import SwiftUI
import NetMonitorCore

struct DNSLookupToolView: View {
    @Environment(\.appAccentColor) private var accentColor
    @State private var hostname = ""
    @State private var recordType: DNSRecordType = .a
    @State private var viewModel: DNSLookupToolViewModel
    @AppStorage("netmonitor.lastUsedTarget") private var lastUsedTarget: String = ""

    init(viewModel: DNSLookupToolViewModel = .init()) { _viewModel = State(initialValue: viewModel) }

    var body: some View {
        ToolSheetContainer(
            title: "DNS Lookup",
            iconName: "magnifyingglass",
            closeAccessibilityID: "dns_button_close",
            inputArea: { inputArea },
            outputArea: { outputArea },
            footerContent: { footer }
        )
        .explaining(insightRequest, screen: "dns")
        .onAppear {
            if hostname.isEmpty && !lastUsedTarget.isEmpty {
                hostname = lastUsedTarget
            }
        }
        .onDisappear {
            viewModel.cancel()
        }
    }

    // MARK: - Input Area

    private var inputArea: some View {
        HStack(spacing: 12) {
            TextField("Hostname (e.g., example.com)", text: $hostname)
                .textFieldStyle(.roundedBorder)
                .onSubmit { runLookup() }
                .disabled(viewModel.isRunning)
                .accessibilityIdentifier("dns_textfield_hostname")

            Picker("Type", selection: $recordType) {
                ForEach(DNSRecordType.allCases, id: \.self) { type in
                    Text(type.rawValue).tag(type)
                }
            }
            .frame(width: 100)
            .disabled(viewModel.isRunning)
            .accessibilityIdentifier("dns_picker_type")

            Button("Lookup") {
                runLookup()
            }
            .buttonStyle(.borderedProminent)
            .disabled(hostname.isEmpty || viewModel.isRunning)
            .accessibilityIdentifier("dns_button_lookup")
        }
        .padding()
    }

    // MARK: - Output Area

    private var outputArea: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                if viewModel.results.isEmpty && viewModel.errorMessage == nil && !viewModel.isRunning {
                    Text("Enter a hostname and select a record type to query")
                        .foregroundStyle(MacTheme.Colors.labelTertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 40)
                } else {
                    ForEach(Array(viewModel.results.enumerated()), id: \.offset) { _, result in
                        resultRow(result)
                    }
                    .accessibilityIdentifier("dns_section_results")

                    if let error = viewModel.errorMessage {
                        Text(error)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("dns_label_error")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .background(MacTheme.Colors.subtleBackground)
    }

    private func resultRow(_ result: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconForResult(result))
                .foregroundStyle(accentColor)
                .frame(width: 20)

            Text(result)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    private func iconForResult(_ _: String) -> String {
        switch recordType {
        case .a, .aaaa:
            return "network"
        case .mx:
            return "envelope"
        case .txt:
            return "text.quote"
        case .cname:
            return "arrow.triangle.branch"
        case .ns:
            return "server.rack"
        case .soa:
            return "doc.text"
        case .ptr:
            return "arrow.uturn.backward"
        case .caa:
            return "checkmark.shield"
        case .srv:
            return "point.3.connected.trianglepath.dotted"
        case .https:
            return "lock.shield"
        }
    }

    /// What the "Explain" strip explains: the finished result on screen (#448).
    private var insightRequest: InsightRequest? {
        guard !viewModel.isRunning, !viewModel.results.isEmpty else { return nil }
        return ToolInsightBuilder.dnsAnswers(domain: viewModel.queriedHost, recordType: viewModel.queriedType, answers: viewModel.results)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            if viewModel.isRunning {
                ProgressView()
                    .scaleEffect(0.7)
                Text("Querying DNS...")
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
            } else if !viewModel.results.isEmpty {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("\(viewModel.results.count) record(s) found")
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
            } else if viewModel.errorMessage != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Query failed")
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
            } else {
                Text("Query DNS records for any hostname")
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
            }

            Spacer()

            if !viewModel.results.isEmpty && !viewModel.isRunning {
                Button("Clear") {
                    viewModel.clear()
                }
                .accessibilityIdentifier("dns_button_clear")
            }
        }
        .padding()
    }

    // MARK: - Actions

    private func runLookup() {
        guard !hostname.isEmpty else { return }

        lastUsedTarget = hostname
        viewModel.lookup(hostname: hostname, recordType: recordType)
    }
}

#Preview {
    DNSLookupToolView()
}
