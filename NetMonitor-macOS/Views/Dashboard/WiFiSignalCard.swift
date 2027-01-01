//
//  WiFiSignalCard.swift
//  NetMonitor-macOS
//
//  Card displaying WiFi signal strength with real-time trend graph.
//

import SwiftUI
import NetMonitorCore

/// Model for tracking signal strength history
struct SignalSample: Identifiable {
    let id = UUID()
    let timestamp: Date
    let rssi: Int
}

/// Card displaying WiFi signal strength with trend visualization
struct WiFiSignalCard: View {
    @Environment(\.modelContext) private var modelContext

    @State private var currentRSSI: Int?
    @State private var currentChannel: Int?
    @State private var linkSpeed: Int?
    @State private var ssid: String?
    @State private var isLoading = true
    @State private var signalHistory: [SignalSample] = []
    @State private var isMonitoring = false
    @State private var monitorTask: Task<Void, Never>?

    private let reading: @Sendable () async throws -> ConnectionInfo
    private let interval: Duration
    private let maxHistoryCount = 60 // ~2 minutes at 2-second intervals

    init(
        interval: Duration = .seconds(2),
        reading: @escaping @Sendable () async throws -> ConnectionInfo = { try await NetworkInfoService().getCurrentConnection() }
    ) {
        (self.interval, self.reading) = (interval, reading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Header — compact, matches other card style
            HStack {
                Circle().fill(isMonitoring ? MacTheme.Colors.success : MacTheme.Colors.labelTertiary)
                    .frame(width: 5, height: 5)
                Text("WIFI SIGNAL")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
                    .tracking(1.4)
                Spacer()
                Button(action: toggleMonitoring) {
                    Image(systemName: isMonitoring ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(isMonitoring ? .orange : MacTheme.Colors.info)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("wifiSignal_button_toggle")
                if let ssid = ssid {
                    Text(ssid)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(MacTheme.Colors.info)
                        .tracking(1)
                        .lineLimit(1)
                }
            }

            if isLoading {
                CardLoadingSkeleton(showChart: true, lineCount: 2)
            } else if (currentRSSI ?? 0) == 0 { // 0: Wi-Fi is on but hasn't joined a network (#1234).
                CardEmptyState(
                    icon: "wifi.slash",
                    title: "No WiFi",
                    description: "Connect to a wireless network"
                )
            } else {
                // Compact signal row: RSSI + quality + bars + details
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text("\(currentRSSI ?? 0)")
                                .font(.system(size: 20, weight: .bold, design: .rounded))
                                .foregroundStyle(MacTheme.Colors.textPrimary)
                            Text("dBm")
                                .font(.system(size: 9))
                                .foregroundStyle(MacTheme.Colors.labelTertiary)
                        }
                        Text(signalQualityLabel)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(signalQualityColor)
                    }

                    signalBarsView

                    Spacer()

                    // Info column
                    VStack(alignment: .trailing, spacing: 2) {
                        if let channel = currentChannel {
                            Text("Ch \(channel)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(MacTheme.Colors.textSecondary)
                        }
                        if let speed = linkSpeed {
                            Text("\(speed) Mbps")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(MacTheme.Colors.textSecondary)
                        }
                        if !signalHistory.isEmpty {
                            let avg = signalHistory.map(\.rssi).reduce(0, +) / signalHistory.count
                            Text("Avg \(avg)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(MacTheme.Colors.textSecondary)
                        }
                    }
                }

                // Compact sparkline
                if !signalHistory.isEmpty {
                    MiniSparklineView(
                        data: signalHistory.map { Double($0.rssi) },
                        color: signalQualityColor,
                        lineWidth: 1.5,
                        showPulse: true,
                        height: 34
                    )
                }
            }
        }
        .macGlassCard(cornerRadius: 14, padding: 10, statusGlow: MacTheme.Colors.info)
        .task {
            await loadInitialSignal()
        }
        .onDisappear {
            stopMonitoring()
        }
    }

    // MARK: - Computed Properties

    private var signalQualityLabel: String {
        guard let rssi = currentRSSI else { return "Unknown" }
        switch rssi {
        case -50...0: return "Excellent"
        case -60..<(-50): return "Very Good"
        case -70..<(-60): return "Good"
        case -80..<(-70): return "Fair"
        default: return "Weak"
        }
    }

    private var signalQualityColor: Color {
        guard let rssi = currentRSSI else { return MacTheme.Colors.labelTertiary }
        switch rssi {
        case -60...0: return MacTheme.Colors.success
        case -70..<(-60): return MacTheme.Colors.warning
        case -80..<(-70): return .orange
        default: return MacTheme.Colors.error
        }
    }

    private var signalBarsView: some View {
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(0..<4, id: \.self) { index in
                RoundedRectangle(cornerRadius: 2)
                    .fill(barColor(for: index))
                    .frame(width: 6, height: CGFloat((index + 1) * 6) + 4)
            }
        }
    }

    private func barColor(for index: Int) -> Color {
        guard let rssi = currentRSSI else { return MacTheme.Colors.hairline }
        let barsFilled: Int
        switch rssi {
        case -50...0: barsFilled = 4
        case -60..<(-50): barsFilled = 3
        case -70..<(-60): barsFilled = 2
        case -80..<(-70): barsFilled = 1
        default: barsFilled = 0
        }
        return index < barsFilled ? signalQualityColor : MacTheme.Colors.hairline
    }

    // MARK: - Actions

    private func loadInitialSignal() async {
        isLoading = true
        await refreshSignal()
        isLoading = false
        // Auto-start monitoring so the sparkline begins populating immediately
        if currentRSSI != nil && !isMonitoring && !Task.isCancelled {
            startMonitoring()
        }
    }

    private func toggleMonitoring() {
        if isMonitoring {
            stopMonitoring()
        } else {
            startMonitoring()
        }
    }

    private func startMonitoring() {
        isMonitoring = true
        monitorTask = Task {
            while !Task.isCancelled {
                await refreshSignal()
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func stopMonitoring() {
        isMonitoring = false
        monitorTask?.cancel()
        monitorTask = nil
    }

    private func refreshSignal() async {
        do {
            let info = try await reading()
            guard info.connectionType == .wifi else {
                // Not WiFi - clear values
                currentRSSI = nil
                currentChannel = nil
                linkSpeed = nil
                ssid = nil
                return
            }

            currentRSSI = info.signalStrength
            currentChannel = info.channel
            linkSpeed = info.linkSpeed
            ssid = info.ssid

            // Add to history
            if let rssi = info.signalStrength, rssi != 0 {
                let sample = SignalSample(timestamp: Date(), rssi: rssi)
                await MainActor.run {
                    signalHistory.append(sample)
                    // Trim old history
                    if signalHistory.count > maxHistoryCount {
                        signalHistory.removeFirst(signalHistory.count - maxHistoryCount)
                    }
                }
            }
        } catch {
            // Silently handle errors - just don't update
        }
    }
}

// MARK: - Preview

#if DEBUG
#Preview {
    VStack {
        WiFiSignalCard()
            .frame(width: 350)
    }
    .padding()
    .background(Color.black)
}
#endif
