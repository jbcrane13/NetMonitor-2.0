import SwiftUI
import NetMonitorCore
import SwiftData

struct ContentView: View {
    private let env: AppEnvironment
    @State private var selectedTab: Tab = UITestBootstrap.usesScanDeadlineFixture ? .map : .dashboard
    @State private var selectedSidebarTab: Tab? = UITestBootstrap.usesScanDeadlineFixture ? .map : .dashboard
    // Observe ThemeManager so the entire view tree re-renders on accent color change
    @State private var themeManager = ThemeManager.shared
    @State private var dashboardVM: DashboardViewModel
    @Environment(\.horizontalSizeClass) var sizeClass

    init(env: AppEnvironment) {
        self.env = env
        _dashboardVM = State(initialValue: DashboardViewModel(
            networkMonitor: env.networkMonitor,
            wifiService: env.wifiInfo,
            publicIPService: env.publicIP,
            deviceDiscoveryService: env.deviceDiscovery,
            macConnectionService: env.macConnection,
            networkProfileManager: UITestNetworkMove.manager ?? NetworkProfileManager(),
            reviewPrompt: RateAppService.reviewPrompt
        ))
    }

    enum Tab: String, CaseIterable {
        case dashboard
        case map
        case tools
        case timeline

        var title: String {
            switch self {
            case .dashboard: "Dashboard"
            case .map: "Map"
            case .tools: "Tools"
            case .timeline: "Timeline"
            }
        }

        var icon: String {
            switch self {
            case .dashboard: "gauge.with.dots.needle.bottom.50percent"
            case .map: "network"
            case .tools: "wrench.and.screwdriver"
            case .timeline: "clock.arrow.circlepath"
            }
        }
    }

    var body: some View {
        Group {
            if sizeClass == .regular {
                NavigationSplitView {
                    iPadSidebar
                } detail: {
                    detailView
                }
            } else {
                TabView(selection: $selectedTab) {
                    DashboardView(env: env)
                        .tabItem {
                            Label(Tab.dashboard.title, systemImage: Tab.dashboard.icon)
                        }
                        .tag(Tab.dashboard)
                        .accessibilityIdentifier("contentView_tab_dashboard")

                    NetworkMapView(env: env)
                        .tabItem {
                            Label(Tab.map.title, systemImage: Tab.map.icon)
                        }
                        .tag(Tab.map)
                        .accessibilityIdentifier("contentView_tab_map")

                    ToolsView(env: env)
                        .tabItem {
                            Label(Tab.tools.title, systemImage: Tab.tools.icon)
                        }
                        .tag(Tab.tools)
                        .accessibilityIdentifier("contentView_tab_tools")

                    TimelineView(env: env)
                        .tabItem {
                            Label(Tab.timeline.title, systemImage: Tab.timeline.icon)
                        }
                        .tag(Tab.timeline)
                        .accessibilityIdentifier("contentView_tab_timeline")
                }
            }
        }
        .tint(themeManager.accent)
        .accessibilityIdentifier("screen_main")
        // The sidebar shows the network on every page, but the Dashboard refreshes it only while open (#1125).
        .onReceive(NotificationCenter.default.publisher(for: .networkProfilesDidChange)) { _ in
            dashboardVM.refreshAvailableNetworks()
            env.wifiInfo.refreshWiFiInfo()
        }
    }

    // MARK: - iPad Sidebar

    private var iPadSidebar: some View {
        List(selection: $selectedSidebarTab) {
            // Network status section
            Section {
                Self.iPadNetworkStatusRow(dashboardVM: dashboardVM, accent: themeManager.accent)
            } header: {
                Text("NETWORK")
                    .font(.system(size: 10, weight: .black))
                    .tracking(1.2)
            }

            // Navigation sections
            Section {
                ForEach(Tab.allCases, id: \.self) { tab in
                    iPadSidebarRow(tab: tab)
                        .tag(tab)
                        .accessibilityIdentifier("contentView_tab_\(tab.rawValue)")
                }
            } header: {
                Text("NAVIGATE")
                    .font(.system(size: 10, weight: .black))
                    .tracking(1.2)
            }
        }
        .scrollContentBackground(.hidden)
        .liquidGlassBackground()
        .navigationTitle("NetMonitor")
    }

    /// Network status summary row at the top of the iPad sidebar
    static func iPadNetworkStatusRow(dashboardVM: DashboardViewModel, accent: Color) -> some View {
        HStack(spacing: 10) {
            // Connection type icon
            ZStack {
                Circle()
                    .fill(dashboardVM.isConnected ? accent.opacity(0.15) : Color.gray.opacity(0.15))
                    .frame(width: 36, height: 36)

                Image(systemName: dashboardVM.isConnected ? dashboardVM.connectionTypeIcon : "wifi.slash")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(dashboardVM.isConnected ? accent : .gray)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(dashboardVM.networkName.isEmpty ? "No Network" : dashboardVM.networkName)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .accessibilityIdentifier("sidebar_label_networkName")

                    if dashboardVM.isConnected {
                        Text("ACTIVE")
                            .font(.system(size: 8, weight: .black, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.7), in: RoundedRectangle(cornerRadius: 3))
                    }
                }

                HStack(spacing: 8) {
                    IPadDeviceCountBadge(viewModel: dashboardVM).foregroundStyle(.secondary)

                    if let time = dashboardVM.sidebarGatewayText {
                        let latency = time == "—" ? nil : dashboardVM.gatewayLatency
                        HStack(spacing: 3) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 9))
                            Text(time)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .accessibilityIdentifier("sidebar_label_gatewayLatency")
                        }
                        .foregroundStyle(latency.map { $0 < 20 ? Color.green : $0 < 80 ? .yellow : .red } ?? .secondary)
                    }
                }
            }

            Spacer()
        }
    }

    /// Enhanced sidebar row for iPad with selection indicator
    private func iPadSidebarRow(tab: Tab) -> some View {
        HStack(spacing: 10) {
            // Selection indicator bar
            if selectedSidebarTab == tab {
                RoundedRectangle(cornerRadius: 2)
                    .fill(themeManager.accent)
                    .frame(width: 3, height: 16)
            } else {
                Spacer().frame(width: 3)
            }

            Image(systemName: tab.icon)
                .font(.system(size: 14, weight: selectedSidebarTab == tab ? .bold : .medium))
                .foregroundStyle(selectedSidebarTab == tab ? themeManager.accent : .secondary)
                .frame(width: 20)

            Text(tab.title)
                .font(.system(size: 14, weight: selectedSidebarTab == tab ? .semibold : .regular))

            Spacer()

            // Badge for tools — show category count
            if tab == .tools {
                Text("\(IOSToolCategory.allCases.count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            }
        }
    }

    @ViewBuilder
    private var detailView: some View {
        switch selectedSidebarTab ?? .dashboard {
        case .dashboard: DashboardView(env: env, viewModel: dashboardVM)
        case .map: NetworkMapView(env: env)
        case .tools: ToolsView(env: env)
        case .timeline: TimelineView(env: env)
        }
    }
}

private struct IPadDeviceCountBadge: View {
    let viewModel: DashboardViewModel

    var body: some View {
        let count = viewModel.deviceCount
        if count > 0 {
            HStack(spacing: 3) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 9))
                Text("\(count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .accessibilityIdentifier("sidebar_label_deviceCount")
            }
        }
    }
}

#Preview {
    let env = AppEnvironment.live()
    ContentView(env: env)
        .environment(env)
        .modelContainer(for: [], inMemory: true)
}
