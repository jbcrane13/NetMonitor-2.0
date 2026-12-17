import SwiftUI
import NetMonitorCore

struct ToolsView: View {
    private let env: AppEnvironment
    @State private var viewModel: ToolsViewModel

    init(env: AppEnvironment) {
        self.env = env
        _viewModel = State(initialValue: ToolsViewModel(
            deviceDiscoveryService: env.deviceDiscovery,
            gatewayService: Self.makeGatewayService(),
            reviewPrompt: RateAppService.reviewPrompt
        ))
    }

    private static func makeGatewayService() -> any GatewayServiceProtocol {
        #if DEBUG
        if let fake = UITestNoGatewayService.ifRequested {
            return fake
        }
        #endif
        return GatewayService()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Layout.sectionSpacing) {
                    QuickActionsSection(viewModel: viewModel)

                    ToolsGridSection()

                    RecentActivitySection(viewModel: viewModel)
                }
                .padding(.horizontal, Theme.Layout.screenPadding)
                .padding(.bottom, Theme.Layout.sectionSpacing)
            }
            .themedBackground()
            .navigationTitle("Tools")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .navigationDestination(for: ToolDestination.self) { destination in
                destination.view(env: env)
            }
            .accessibilityIdentifier("screen_tools")
        }
    }
}

/// Navigation destinations for network tools
enum ToolDestination: Hashable {
    case ping
    case traceroute
    case dnsLookup
    case portScanner
    case bonjour
    case speedTest
    case whois
    case wakeOnLAN
    case webBrowser
    case networkMonitor
    case subnetCalculator
    case worldPing
    case geoTrace
    case sslMonitor
    case roomScanner
    case wifiHeatmap
    case portForwards
    // Guided troubleshooter (#451)
    case troubleshoot
    // Ask your network (#452)
    case ask
    @ViewBuilder
    @MainActor
    func view(env: AppEnvironment) -> some View {
        let target = TargetManager.shared.currentTarget
        switch self {
        case .ping:
            PingToolView(initialHost: target)
        case .traceroute:
            TracerouteToolView(initialHost: target)
        case .dnsLookup:
            DNSLookupToolView(initialDomain: target)
        case .portScanner:
            PortScannerToolView(initialHost: target)
        case .bonjour:
            BonjourDiscoveryToolView()
        case .speedTest:
            SpeedTestToolView()
        case .whois:
            WHOISToolView(initialDomain: target)
        case .wakeOnLAN:
            WakeOnLANToolView()
        case .webBrowser:
            WebBrowserToolView()
        case .networkMonitor:
            NetworkMapView(env: env)
        case .subnetCalculator:
            SubnetCalculatorToolView()
        case .worldPing:
            WorldPingToolView(initialHost: target)
        case .geoTrace:
            GeoTraceView(initialHost: target)
        case .sslMonitor:
            SSLCertificateMonitorView()
        case .roomScanner:
            RoomPlanScannerView()
        case .wifiHeatmap:
            HeatmapSurveyView()
        case .portForwards:
            PortForwardsToolView(env: env)
        // Guided troubleshooter (#451)
        case .troubleshoot:
            TroubleshootToolView(env: env)
        // Ask your network (#452)
        case .ask:
            AskToolView(env: env)
        }
    }
}

struct QuickActionsSection: View {
    let viewModel: ToolsViewModel
    @State private var showingTargetSheet = false
    var targetManager = TargetManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.itemSpacing) {
            Text("Quick Actions")
                .font(.headline)
                .foregroundStyle(Theme.Colors.textPrimary)

            HStack(spacing: Theme.Layout.itemSpacing) {
                // Set Target
                Button {
                    showingTargetSheet = true
                } label: {
                    VStack(spacing: Theme.Layout.smallCornerRadius) {
                        Image(systemName: targetManager.currentTarget != nil ? "scope" : "target")
                            .font(.title2)
                            .foregroundStyle(targetManager.currentTarget != nil ? Theme.Colors.success : Theme.Colors.accent)

                        if let target = targetManager.currentTarget {
                            Text(target)
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundStyle(Theme.Colors.success)
                                .multilineTextAlignment(.center)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                        } else {
                            Text("Set Target")
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundStyle(Theme.Colors.textPrimary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .minimumScaleFactor(0.8)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .glassCard(cornerRadius: 16, padding: 0)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("quickAction_button_setTarget")

                NavigationLink(value: ToolDestination.speedTest) {
                    VStack(spacing: Theme.Layout.smallCornerRadius) {
                        Image(systemName: "speedometer")
                            .font(.title2)
                            .foregroundStyle(Theme.Colors.success)

                        Text("Speed Test")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundStyle(Theme.Colors.textPrimary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .glassCard(cornerRadius: 16, padding: 0)
                }
                .accessibilityIdentifier("quickAction_button_speedTest")

                VStack(spacing: 0) {
                    QuickActionButton(
                        title: "Ping Gateway",
                        icon: "arrow.up.arrow.down",
                        color: Theme.Colors.info,
                        isLoading: false
                    ) {
                        Task {
                            await viewModel.pingGateway()
                        }
                    }

                    if let result = viewModel.lastGatewayResult {
                        Text(result)
                            .font(.caption2)
                            .foregroundStyle(viewModel.lastGatewayOutcome?.color ?? Theme.Colors.textSecondary)
                            .padding(.top, 4)
                            .transition(.opacity)
                    }
                }
            }
        }
        .sheet(isPresented: $showingTargetSheet) {
            SetTargetSheet()
        }
    }
}

// MARK: - Set Target Sheet

struct SetTargetSheet: View {
    @Environment(\.dismiss) private var dismiss
    private var targetManager = TargetManager.shared
    @State private var newTarget: String = ""
    @FocusState private var isTextFieldFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                // Input section
                Section {
                    HStack {
                        TextField("Hostname or IP address", text: $newTarget)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($isTextFieldFocused)
                            .submitLabel(.done)
                            .onSubmit {
                                setAndDismiss(newTarget)
                            }
                            .accessibilityIdentifier("setTarget_textfield_address")

                        if !newTarget.isEmpty {
                            Button {
                                setAndDismiss(newTarget)
                            } label: {
                                Image(systemName: "arrow.right.circle.fill")
                                    .foregroundStyle(Theme.Colors.accent)
                            }
                            .accessibilityIdentifier("setTarget_button_set")
                        }
                    }
                } header: {
                    Text("Enter Target")
                        .foregroundStyle(Theme.Colors.textSecondary)
                } footer: {
                    Text("This address will pre-fill Ping, Traceroute, DNS, Port Scanner, and WHOIS tools.")
                        .foregroundStyle(Theme.Colors.textTertiary)
                }
                .listRowBackground(Theme.Colors.glassBackground)

                // Current target
                if let current = targetManager.currentTarget {
                    Section {
                        HStack {
                            Image(systemName: "scope")
                                .foregroundStyle(Theme.Colors.success)
                            Text(current)
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(Theme.Colors.textPrimary)
                            Spacer()
                            Button {
                                targetManager.clearSelection()
                            } label: {
                                Text("Clear")
                                    .font(.caption)
                                    .foregroundStyle(Theme.Colors.error)
                            }
                            .accessibilityIdentifier("setTarget_button_clear")
                        }
                    } header: {
                        Text("Active Target")
                            .foregroundStyle(Theme.Colors.textSecondary)
                    }
                    .listRowBackground(Theme.Colors.glassBackground)
                }

                // Saved targets
                if !targetManager.savedTargets.isEmpty {
                    Section {
                        ForEach(targetManager.savedTargets, id: \.self) { target in
                            Button {
                                targetManager.setTarget(target)
                                dismiss()
                            } label: {
                                HStack {
                                    Text(target)
                                        .font(.system(.body, design: .monospaced))
                                        .foregroundStyle(Theme.Colors.textPrimary)
                                    Spacer()
                                    if target == targetManager.currentTarget {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Theme.Colors.success)
                                    }
                                }
                            }
                            .accessibilityIdentifier("setTarget_saved_\(target.replacingOccurrences(of: ".", with: "_"))")
                        }
                        .onDelete { offsets in
                            targetManager.removeFromSaved(at: offsets)
                        }
                    } header: {
                        Text("Saved Targets")
                            .foregroundStyle(Theme.Colors.textSecondary)
                    }
                    .listRowBackground(Theme.Colors.glassBackground)
                }
            }
            .scrollContentBackground(.hidden)
            .themedBackground()
            .navigationTitle("Set Target")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .accessibilityIdentifier("setTarget_button_cancel")
                }
            }
            .onAppear {
                newTarget = targetManager.currentTarget ?? ""
                isTextFieldFocused = true
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func setAndDismiss(_ target: String) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        targetManager.setTarget(trimmed)
        dismiss()
    }
}

struct QuickActionButton: View {
    let title: String
    let icon: String
    let color: Color
    var isLoading: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: Theme.Layout.smallCornerRadius) {
                if isLoading {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: color))
                        .scaleEffect(0.8)
                        .frame(height: 24)
                } else {
                    Image(systemName: icon)
                        .font(.title2)
                        .foregroundStyle(color)
                }

                Text(title)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .glassCard(cornerRadius: 16, padding: 0)
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
        .accessibilityIdentifier("quickAction_\(title.lowercased().replacingOccurrences(of: " ", with: "_"))")
    }
}

/// Groups iOS tools into logical categories for easier scanning.
enum IOSToolCategory: String, CaseIterable, Identifiable {
    case diagnostics = "Diagnostics"
    case discovery   = "Discovery"
    case monitoring  = "Monitoring"
    case actions     = "Actions"

    var id: String { rawValue }

    var iconName: String {
        switch self {
        case .diagnostics: return "stethoscope"
        case .discovery:   return "magnifyingglass.circle"
        case .monitoring:  return "chart.line.uptrend.xyaxis"
        case .actions:     return "bolt.circle"
        }
    }
}

struct ToolsGridSection: View {
    private let categorizedTools: [(category: IOSToolCategory, tools: [ToolItem])] = [
        (.diagnostics, [
            ToolItem(name: "Ping", icon: "arrow.up.arrow.down", color: Theme.Colors.accent,
                     description: "Test host reachability", destination: .ping),
            ToolItem(name: "Traceroute", icon: "point.topleft.down.to.point.bottomright.curvepath", color: Theme.Colors.info,
                     description: "Trace network path", destination: .traceroute),
            ToolItem(name: "DNS Lookup", icon: "globe", color: Theme.Colors.success, description: "Query DNS records", destination: .dnsLookup),
            ToolItem(name: "WHOIS", icon: "doc.text.magnifyingglass", color: Theme.Colors.info,
                     description: "Domain information", destination: .whois),
            // Guided troubleshooter (#451)
            ToolItem(name: "Troubleshoot", icon: "stethoscope", color: Theme.Colors.warning,
                     description: "Find what's wrong", destination: .troubleshoot),
        ]),
        (.discovery, [
            ToolItem(name: "Port Scanner", icon: "door.left.hand.open", color: Theme.Colors.warning,
                     description: "Scan open ports", destination: .portScanner),
            ToolItem(name: "Bonjour", icon: "bonjour", color: Theme.Colors.accent, description: "Discover services", destination: .bonjour),
            ToolItem(name: "Subnet Calc", icon: "square.split.bottomrightquarter", color: .purple,
                     description: "Calculate subnet ranges", destination: .subnetCalculator),
            ToolItem(name: "Port Forwards", icon: "arrow.left.arrow.right.circle", color: Theme.Colors.warning,
                     description: "Router UPnP forwards", destination: .portForwards),
        ]),
        (.monitoring, [
            ToolItem(name: "Speed Test", icon: "speedometer", color: Theme.Colors.success, description: "Test bandwidth", destination: .speedTest),
            ToolItem(name: "World Ping", icon: "globe.americas", color: .teal, description: "Global latency check", destination: .worldPing),
            ToolItem(name: "SSL Monitor", icon: "lock.shield", color: .green, description: "Certificate expiry check", destination: .sslMonitor),
            ToolItem(name: "Wi-Fi Heatmap", icon: "wifi.circle", color: .cyan, description: "Map signal strength", destination: .wifiHeatmap),
            ToolItem(name: "Room Scanner", icon: "cube.transparent", color: .indigo,
                     description: "3D room scan for heatmap", destination: .roomScanner),
        ]),
        (.actions, [
            ToolItem(name: "Wake on LAN", icon: "power", color: Theme.Colors.error, description: "Wake devices remotely", destination: .wakeOnLAN),
            ToolItem(name: "Geo Trace", icon: "map", color: .mint, description: "Visual route on map", destination: .geoTrace),
            ToolItem(name: "Web Browser", icon: "safari.fill", color: Theme.Colors.info,
                     description: "Browse network sites", destination: .webBrowser),
        ]),
    ]

    // Ask your network (#452): in Monitoring, only with the on-device model.
    var showsAsk = AskToolViewModel.isAvailable

    private func askTools(in category: IOSToolCategory) -> [ToolItem] {
        guard category == .monitoring, showsAsk else { return [] }
        return [ToolItem(name: "Ask", icon: "questionmark.bubble", color: Theme.Colors.accent,
                         description: "Ask about your network", destination: .ask)]
    }

    private let columns = [
        GridItem(.flexible(), spacing: Theme.Layout.itemSpacing),
        GridItem(.flexible(), spacing: Theme.Layout.itemSpacing)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            ForEach(categorizedTools, id: \.category.id) { section in
                VStack(alignment: .leading, spacing: Theme.Layout.itemSpacing) {
                    // Section header
                    HStack(spacing: 6) {
                        Image(systemName: section.category.iconName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.Colors.textTertiary)
                        Text(section.category.rawValue.uppercased())
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Theme.Colors.textTertiary)
                            .tracking(1.2)
                    }
                    .padding(.leading, 4)
                    .accessibilityIdentifier("tools_section_\(section.category.rawValue.lowercased())")

                    LazyVGrid(columns: columns, spacing: Theme.Layout.itemSpacing) {
                        ForEach(section.tools + askTools(in: section.category)) { tool in
                            ToolCard(tool: tool)
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("tools_section_grid")
    }
}

struct ToolItem: Identifiable {
    var id: String { name }
    let name: String
    let icon: String
    let color: Color
    let description: String
    let destination: ToolDestination
}

struct ToolCard: View {
    let tool: ToolItem

    var body: some View {
        NavigationLink(value: tool.destination) {
            VStack(alignment: .leading, spacing: Theme.Layout.smallCornerRadius) {
                HStack {
                    Image(systemName: tool.icon)
                        .font(.title3)
                        .foregroundStyle(tool.color)
                        .frame(width: 36, height: 36)
                        .background(tool.color.opacity(0.2))
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Layout.smallCornerRadius))

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.Colors.textTertiary)
                }

                Text(tool.name)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.Colors.textPrimary)

                Text(tool.description)
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard()
            .accessibilityIdentifier("tools_card_\(tool.name.lowercased().replacingOccurrences(of: " ", with: "_"))")
        }
    }
}

struct RecentActivitySection: View {
    let viewModel: ToolsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.itemSpacing) {
            HStack {
                Text("Recent Activity")
                    .font(.headline)
                    .foregroundStyle(Theme.Colors.textPrimary)

                Spacer()

                if !viewModel.recentResults.isEmpty {
                    Button("Clear") {
                        viewModel.clearActivity()
                    }
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .accessibilityIdentifier("tools_button_clearActivity")
                }
            }

            if viewModel.recentResults.isEmpty {
                emptyState
            } else {
                GlassCard {
                    VStack(spacing: 0) {
                        ForEach(Array(viewModel.recentResults.enumerated()), id: \.element.id) { index, activity in
                            ActivityRow(activity: activity)

                            if index < viewModel.recentResults.count - 1 {
                                Divider()
                                    .background(Theme.Colors.glassBorder)
                                    .padding(.vertical, 8)
                            }
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("tools_section_recentActivity")
    }

    private var emptyState: some View {
        GlassCard {
            VStack(spacing: Theme.Layout.smallCornerRadius) {
                Image(systemName: "clock")
                    .font(.title)
                    .foregroundStyle(Theme.Colors.textTertiary)
                Text("No recent activity")
                    .font(.subheadline)
                    .foregroundStyle(Theme.Colors.textSecondary)
                Text("Run a tool to see results here")
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }
    }
}

struct ActivityRow: View {
    let activity: ToolActivityItem

    var body: some View {
        HStack(spacing: Theme.Layout.itemSpacing) {
            Circle()
                .fill(activity.success ? Theme.Colors.success : Theme.Colors.error)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(activity.tool)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.Colors.textPrimary)

                    Text(activity.target)
                        .font(.caption)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .fontDesign(.monospaced)
                }

                Text(activity.result)
                    .font(.caption)
                    .foregroundStyle(activity.success ? Theme.Colors.success : Theme.Colors.error)
            }

            Spacer()

            Text(activity.timeAgoText)
                .font(.caption2)
                .foregroundStyle(Theme.Colors.textTertiary)
        }
        .accessibilityIdentifier("tools_row_\(activity.tool.lowercased())\(activity.target)")
    }
}

#Preview {
    let env = AppEnvironment.live()
    ToolsView(env: env)
        .environment(env)
}

private extension GatewayPingOutcome {
    /// Green only for an answer: a timeout is a failure, and "could not detect" is not a success.
    var color: Color {
        switch self {
        case .answered: Theme.Colors.success
        case .timedOut: Theme.Colors.error
        case .undetected: Theme.Colors.warning
        }
    }
}
