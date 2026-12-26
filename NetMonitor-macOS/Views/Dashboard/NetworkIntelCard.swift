//
//  NetworkIntelCard.swift
//  NetMonitor
//
//  Live network intelligence summary for IT professionals.
//

import SwiftUI
import NetMonitorCore

/// Compact network intelligence card — active connections, listeners, DNS health, events.
struct NetworkIntelCard: View {
    @State private var viewModel = NetworkIntelViewModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header
            HStack {
                Circle().fill(MacTheme.Colors.info).frame(width: 5, height: 5)
                Text("NETWORK INTEL")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
                    .tracking(1.4)
                Spacer()
                if !viewModel.isLoading {
                    Text("LIVE")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(MacTheme.Colors.success)
                        .tracking(1.2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(MacTheme.Colors.success.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
                }
            }

            if viewModel.isLoading {
                CardLoadingSkeleton(showChart: false, lineCount: 4)
            } else {
                // Connection stats grid
                HStack(spacing: 0) {
                    statTile(value: viewModel.counts?.active, label: "ACTIVE", color: MacTheme.Colors.info)
                    Divider().frame(height: 28).opacity(0.2)
                    statTile(value: viewModel.counts?.established, label: "ESTABLISHED", color: MacTheme.Colors.success)
                    Divider().frame(height: 28).opacity(0.2)
                    statTile(value: viewModel.counts?.listening, label: "LISTENING", color: MacTheme.Colors.warning)
                    Divider().frame(height: 28).opacity(0.2)
                    statTile(value: viewModel.counts?.timeWait, label: "TIME_WAIT", color: MacTheme.Colors.textSecondary)
                }
                .padding(.vertical, 4)
                .background(MacTheme.Colors.chartSurfaceShallow, in: RoundedRectangle(cornerRadius: 6))

                // DNS resolver health
                HStack(spacing: 8) {
                    Image(systemName: "network.badge.shield.half.filled")
                        .font(.system(size: 11))
                        .foregroundStyle(dnsHealthColor)
                    Text("DNS")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(MacTheme.Colors.labelSecondary)
                        .tracking(0.8)
                    Text(viewModel.dnsResolver)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MacTheme.Colors.textSecondary)
                        .lineLimit(1)
                    Spacer()
                    if let ms = viewModel.dnsLatencyMs {
                        Text(String(format: "%.0fms", ms))
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(dnsHealthColor)
                    }
                }

                // Recent events feed
                if !viewModel.recentEvents.isEmpty {
                    Divider().background(MacTheme.Colors.cardDivider)
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(viewModel.recentEvents.prefix(3)) { event in
                            HStack(spacing: 6) {
                                Image(systemName: event.icon)
                                    .font(.system(size: 9))
                                    .foregroundStyle(color(for: event.severity))
                                    .frame(width: 12)
                                Text(event.text)
                                    .font(.system(size: 10))
                                    .foregroundStyle(MacTheme.Colors.textSecondary)
                                    .lineLimit(1)
                                Spacer()
                                Text(event.time)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(MacTheme.Colors.labelQuaternary)
                            }
                        }
                    }
                }
            }
        }
        .macGlassCard(cornerRadius: 14, padding: 10, statusGlow: MacTheme.Colors.info)
        .accessibilityIdentifier("dashboard_card_networkIntel")
        .task(priority: .utility) { await refresh() }
    }

    // MARK: - Sub-views

    private func statTile(value: Int?, label: String, color: Color) -> some View {
        VStack(spacing: 2) {
            Text(value.map { "\($0)" } ?? "—")
                .font(.system(size: 16, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
            Text(label)
                .font(.system(size: 7, weight: .bold))
                .foregroundStyle(MacTheme.Colors.labelTertiary)
                .tracking(0.8)
        }
        .frame(maxWidth: .infinity)
    }

    private var dnsHealthColor: Color {
        switch viewModel.dnsHealth {
        case .unknown: .secondary
        case .good: MacTheme.Colors.success
        case .fair: MacTheme.Colors.info
        case .slow: MacTheme.Colors.warning
        case .bad: MacTheme.Colors.error
        }
    }

    private func color(for severity: NetworkIntelViewModel.NetEvent.Severity) -> Color {
        switch severity {
        case .warning: MacTheme.Colors.warning
        case .neutral: MacTheme.Colors.labelSecondary
        case .success: MacTheme.Colors.success
        }
    }

    // MARK: - Data

    private func refresh() async {
        await viewModel.update()

        // Refresh every 10 seconds
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { break }
            await viewModel.update()
        }
    }
}

// MARK: - Preview

#if DEBUG
#Preview {
    NetworkIntelCard()
        .frame(width: 400)
}
#endif
