// swiftlint:disable type_body_length
//
//  MenuBarPopoverView.swift
//  NetMonitor
//
//  Created on 2026-01-13.
//

import SwiftUI
import NetMonitorCore
import SwiftData

struct MenuBarPopoverView: View {
    @Bindable var session: MonitoringSession
    var deviceDiscovery: DeviceDiscoveryCoordinator
    var findRouter: () -> String? = { DefaultTargetsProvider.currentRouter() }
    let onClose: () -> Void
    @Environment(\.presence) private var presence

    var body: some View {
        let latency = gatewayLatency
        VStack(spacing: 0) {
            // Header
            header

            Divider()

            // Connection status + quick stats. Nothing announces a lost network, so the label looks again (#1225).
            SwiftUI.TimelineView(.periodic(from: .now, by: 3)) { _ in connectionStatus }

            Divider()

            // Which network is this? (#645): answered in the Devices list.
            if let identity = deviceDiscovery.identity {
                NetworkIdentityBanner(identity: identity, screen: "menubar", usesSystemColors: true) {
                    onClose()
                    NotificationRouter.shared.open(.devices)
                }
            }

            // Device count + gateway latency
            networkStats(latency)

            Divider()

            // Mini latency graph
            latencySparkline(latency)

            Divider()

            // Quick action buttons
            quickActions

            Divider()

            // Problem devices (offline / high latency)
            problemDevicesSection

            if !problemDevices.isEmpty {
                Divider()
            }

            // Target status list
            targetList

            Divider()

            // Footer actions
            footer
        }
        .frame(width: 320)
        .accessibilityIdentifier("screen_menubar")
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("NetMonitor")
                    .font(.headline)

                HStack(spacing: 4) {
                    Circle()
                        .fill(session.isMonitoring ? Color.green : Color.gray)
                        .frame(width: 8, height: 8)

                    Text(session.isMonitoring ? "Monitoring" : "Stopped")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            // Start/Stop button
            Button {
                if session.isMonitoring {
                    session.stopMonitoring()
                } else {
                    session.startMonitoring()
                }
            } label: {
                Image(systemName: session.isMonitoring ? "stop.fill" : "play.fill")
                    .foregroundStyle(session.isMonitoring ? .red : .green)
            }
            .buttonStyle(.borderless)
            .help(session.isMonitoring ? "Stop Monitoring" : "Start Monitoring")
            .accessibilityIdentifier("menubar_button_monitoringToggle")
        }
        .padding()
    }

    // MARK: - Connection Status

    private var connectionStatus: some View {
        HStack(spacing: 12) {
            let profile = deviceDiscovery.connectedNetwork == nil ? nil : deviceDiscovery.networkProfile
            let connectionType = profile?.connectionType ?? .none
            let isOnline = profile != nil

            // Connection type icon + label
            HStack(spacing: 6) {
                Image(systemName: isOnline ? connectionType.iconName : "wifi.slash")
                    .foregroundStyle(isOnline ? .green : .red)
                    .font(.system(size: 14, weight: .medium))

                VStack(alignment: .leading, spacing: 1) {
                    Text(isOnline ? connectionType.displayName : "No Connection")
                        .font(.caption)
                        .fontWeight(.medium)

                    if let ssid = profile?.name, !ssid.isEmpty, connectionType == .wifi {
                        Text(ssid)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let gw = profile?.gatewayIP, !gw.isEmpty {
                        Text("Gateway: \(gw)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            // Online/Offline badge
            Text(isOnline ? "Online" : "Offline")
                .font(.caption2)
                .fontWeight(.semibold)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(isOnline ? Color.green.opacity(0.15) : Color.red.opacity(0.15))
                .foregroundStyle(isOnline ? .green : .red)
                .clipShape(Capsule())
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .accessibilityIdentifier("menubar_label_connectionStatus")
    }

    // MARK: - Network Stats

    private func networkStats(_ latency: GatewayLatency) -> some View {
        HStack(spacing: 0) {
            // Device count
            networkStatItem(
                value: deviceCountString,
                label: "Devices Online",
                systemImage: "desktopcomputer",
                color: .blue,
                isLoading: deviceDiscovery.isScanning
            )
            .accessibilityIdentifier("menubar_label_devices")

            Divider()
                .frame(height: 36)

            // Gateway latency
            networkStatItem(
                value: latency.current.map { "\(Int($0))ms" } ?? "—",
                label: "Gateway",
                systemImage: "bolt.fill",
                color: gatewayLatencyColor(latency.current),
                isLoading: false
            )
            .accessibilityIdentifier("menubar_label_gatewayLatency")

            Divider()
                .frame(height: 36)

            // Avg target latency
            networkStatItem(
                value: averageLatencyString,
                label: "Avg Latency",
                systemImage: "waveform",
                color: .purple,
                isLoading: false
            )
            .accessibilityIdentifier("menubar_label_latency")
        }
        .padding(.vertical, 10)
    }

    private func networkStatItem(
        value: String,
        label: String,
        systemImage: String,
        color: Color,
        isLoading: Bool
    ) -> some View {
        VStack(spacing: 3) {
            if isLoading {
                ProgressView()
                    .scaleEffect(0.6)
                    .frame(height: 18)
            } else {
                HStack(spacing: 3) {
                    Image(systemName: systemImage)
                        .font(.system(size: 9))
                        .foregroundStyle(color)
                    Text(value)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(color)
                }
            }
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Latency Sparkline

    private func latencySparkline(_ latency: GatewayLatency) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("GATEWAY LATENCY")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .tracking(0.5)

            if latency.history.count > 1 {
                MiniSparklineView(
                    data: latency.history,
                    lineWidth: 1.2,
                    showPulse: true,
                    height: 32,
                    cornerRadius: 6,
                    thresholdColor: { MacTheme.Colors.latencyColor(ms: $0) }
                )
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.white.opacity(0.04))
                    .frame(height: 32)
                    .overlay(
                        Text(latency.current == nil ? latency.emptyText : "Collecting data…")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                    )
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .accessibilityIdentifier("menubar_label_latencySparkline")
    }

    // MARK: - Problem Devices

    /// Devices that are offline or have high latency, surfaced prominently. Past devices and
    /// rows whose network wasn't checked recently are no news (#583). One entry per device: a
    /// device is offline only when every interface is (#594), and its latency is the current one's.
    private var problemDevices: [DeviceProjection] {
        Self.problemDevices(deviceDiscovery.projectedDevices, presence: presence)
    }

    static func problemDevices(_ devices: [DeviceProjection], presence: PresenceSnapshot) -> [DeviceProjection] {
        devices.filter { device in
            let freshness = presence.freshness(of: device)
            guard !presence.isPast(device), freshness != .notCheckedRecently else { return false }
            return freshness == .offline || (device.current.lastLatency ?? 0) > 100
        }
        .prefix(3)
        .map { $0 }
    }

    @ViewBuilder
    private var problemDevicesSection: some View {
        if !problemDevices.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(MacTheme.Colors.warning)
                    Text("ATTENTION")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(MacTheme.Colors.warning)
                        .tracking(0.5)
                }

                ForEach(problemDevices, id: \.id) { device in
                    HStack(spacing: 6) {
                        Image(systemName: device.primary.deviceType.iconName)
                            .font(.system(size: 10))
                            .foregroundStyle(presence.freshness(of: device) == .offline ? .red : MacTheme.Colors.warning)
                            .frame(width: 14)

                        Text(device.displayName)
                            .font(.caption)
                            .lineLimit(1)

                        Spacer()

                        if presence.freshness(of: device) == .offline {
                            Text("Offline")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.red)
                        } else if let latency = device.current.lastLatency {
                            Text("\(Int(latency))ms")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(MacTheme.Colors.warning)
                        }
                    }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .accessibilityIdentifier("menubar_label_problemDevices")
        }
    }

    // MARK: - Quick Actions

    private var quickActions: some View {
        HStack(spacing: 0) {
            popoverQuickAction(
                title: "Scan",
                systemImage: "antenna.radiowaves.left.and.right",
                color: .blue
            ) {
                deviceDiscovery.rescan(.menuBar)
            }
            .disabled(deviceDiscovery.isScanning)
            .accessibilityIdentifier("menubar_button_scan")

            Divider().frame(height: 28)

            popoverQuickAction(
                title: "Ping",
                systemImage: "waveform.path",
                color: .green
            ) {
                WindowOpener.shared.openMainWindow()
                onClose()
            }
            .accessibilityIdentifier("menubar_button_ping")

            Divider().frame(height: 28)

            popoverQuickAction(
                title: "Speed",
                systemImage: "speedometer",
                color: .purple
            ) {
                WindowOpener.shared.openMainWindow()
                onClose()
            }
            .accessibilityIdentifier("menubar_button_speed")
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quick actions")
        .accessibilityIdentifier("menubar_section_quickActions")
    }

    private func popoverQuickAction(
        title: String,
        systemImage: String,
        color: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 12))
                    .foregroundStyle(color)
                Text(title)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Target List

    /// Sorted measurement entries for stable display order (by target name, then host)
    private var sortedEntries: [(id: UUID, measurement: TargetMeasurement)] {
        session.latestResults
            .sorted { lhs, rhs in
                let lName = lhs.value.target?.name ?? lhs.value.target?.host ?? ""
                let rName = rhs.value.target?.name ?? rhs.value.target?.host ?? ""
                return lName.localizedCaseInsensitiveCompare(rName) == .orderedAscending
            }
            .prefix(5)
            .map { (id: $0.key, measurement: $0.value) }
    }

    private var targetList: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(sortedEntries, id: \.id) { entry in
                    targetRow(measurement: entry.measurement)
                        .accessibilityIdentifier("menubar_row_\(entry.id)")
                }

                if session.latestResults.isEmpty {
                    Text(session.activeTargetIDs().isEmpty ? "No targets configured" : "No readings yet")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding()
                }
            }
            .padding(.horizontal)
        }
        .frame(maxHeight: 140)
    }

    /// Display name for a measurement: prefer target name, fall back to host
    private func displayName(for measurement: TargetMeasurement) -> String {
        if let name = measurement.target?.name, !name.isEmpty {
            return name
        }
        if let host = measurement.target?.host, !host.isEmpty {
            return host
        }
        return "Unknown"
    }

    private func targetRow(measurement: TargetMeasurement) -> some View {
        HStack {
            Circle()
                .fill(measurement.isReachable ? Color.green : Color.red)
                .frame(width: 8, height: 8)

            Text(displayName(for: measurement))
                .font(.caption)
                .lineLimit(1)

            Spacer()

            if measurement.isReachable, let latency = measurement.latency {
                Text("\(Int(latency))ms")
                    .font(.caption)
                    .fontDesign(.monospaced)
                    .foregroundStyle(.secondary)
            } else {
                Text("Offline")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button("Open NetMonitor") {
                WindowOpener.shared.openMainWindow()
                onClose()
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("menubar_button_openApp")

            Spacer()

            Button {
                deviceDiscovery.rescan(.menuBar)
            } label: {
                HStack(spacing: 4) {
                    if deviceDiscovery.isScanning {
                        ProgressView()
                            .scaleEffect(0.6)
                            .frame(width: 12, height: 12)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11))
                    }
                    Text(deviceDiscovery.isScanning ? "Scanning…" : "Quick Scan")
                        .font(.caption)
                }
            }
            .buttonStyle(.borderless)
            .disabled(deviceDiscovery.isScanning)
            .accessibilityIdentifier("menubar_button_quickScan")
        }
        .padding()
    }

    // MARK: - Computed Properties

    private var onlineTargetCount: Int { session.onlineTargetCount }
    private var offlineTargetCount: Int { session.offlineTargetCount }
    private var averageLatencyString: String { session.averageLatencyString }

    /// Online devices out of the network's current ones (past devices left out, #583).
    private var deviceCountString: String {
        Self.deviceCountString(deviceDiscovery.projectedDevices, presence: presence)
    }

    /// "online/total" over devices, not rows (#594).
    static func deviceCountString(_ devices: [DeviceProjection], presence: PresenceSnapshot) -> String {
        let current = devices.filter { !presence.isPast($0) }
        let total = current.count
        if total == 0 {
            return "—"
        }
        let online = current.count { presence.freshness(of: $0).isOnline }
        return "\(online)/\(total)"
    }

    var gatewayLatency: GatewayLatency {
        GatewayLatency(session: session, address: findRouter())
    }

    private func gatewayLatencyColor(_ reading: Double?) -> Color {
        guard let latency = reading else { return .secondary }
        if latency < 10 {
            return .green
        }
        if latency < 50 {
            return .yellow
        }
        return .red
    }
}

// MARK: - Preview

#Preview {
// swiftlint:disable:next force_try
    let container = try! ModelContainer(
        for: NetworkTarget.self, TargetMeasurement.self,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    let context = container.mainContext
    let httpService = HTTPMonitorService()
    let icmpService = ICMPMonitorService()
    let tcpService = TCPMonitorService()
    let session = MonitoringSession(
        modelContext: context,
        httpService: httpService,
        icmpService: icmpService,
        tcpService: tcpService
    )
    let profileManager = NetworkProfileManager()
    let discovery = DeviceDiscoveryCoordinator(
        modelContext: context,
        bonjourScanner: BonjourDiscoveryService(),
        networkProfileManager: profileManager,
        dispatcher: DeviceEventDispatcher()
    )

    return MenuBarPopoverView(session: session, deviceDiscovery: discovery, onClose: {})
}

// swiftlint:enable type_body_length
