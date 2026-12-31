import SwiftUI
import NetMonitorCore

/// The newest completed ICMP check for the current gateway and that target's graph.
@MainActor
struct GatewayLatency {
    let current: Double?
    let history: [Double]
    let emptyText: String

    init(session: MonitoringSession?, address: String?) {
        let match = session?.latestResults.filter { _, measurement in
            address?.isEmpty == false && measurement.target?.host == address && measurement.target?.targetProtocol == .icmp
        }.max { $0.value.timestamp < $1.value.timestamp }
        current = match?.value.isReachable == true ? match?.value.latency : nil
        history = current == nil ? [] : (match.flatMap { session?.recentLatencies[$0.key] } ?? [])
        emptyText = match?.value.isReachable == false ? "No reply" : "No gateway readings"
    }
}

/// Row B (right): Rolling gateway latency and timing stats.
struct LatencyAnalysisCard: View {
    let gateway: GatewayLatency
    private var waveformData: [Double] { gateway.history }
    private var stats: LatencyStats { LatencyStats(latencies: waveformData) }
    private var waveformPlaceholder: String { gateway.current == nil ? gateway.emptyText : "Collecting data…" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header with current-value badge
            HStack {
                Circle().fill(MacTheme.Colors.success).frame(width: 5, height: 5)
                Text("LATENCY ANALYSIS \u{00B7} GATEWAY")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
                    .tracking(1.4)
                Spacer()
                if let ms = gateway.current {
                    HStack(spacing: 4) {
                        Text(formatMs(ms) ?? "")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(thresholdColor(ms: ms))
                        Circle()
                            .fill(thresholdColor(ms: ms))
                            .frame(width: 5, height: 5)
                    }
                } else {
                    Text("—")
                        .foregroundStyle(MacTheme.Colors.labelSecondary)
                }
            }

            // Rolling waveform
            waveformView

            // Gradient legend bar
            if !waveformData.isEmpty { gradientLegend }

            // Stats divider + row
            Divider().background(MacTheme.Colors.cardDivider)
            HStack(spacing: 14) {
                statCell(value: formatMs(stats.avg), label: "AVG", ms: stats.avg)
                statCell(value: formatMs(stats.min), label: "MIN", ms: stats.min)
                statCell(value: formatMs(stats.max), label: "MAX", ms: stats.max)
                statCell(value: formatMs(stats.jitter), label: "JITTER", ms: stats.jitter)
                Spacer()
            }
        }
        .macGlassCard(cornerRadius: 14, padding: 10, statusGlow: MacTheme.Colors.info)
        .accessibilityIdentifier("dashboard_card_latencyAnalysis")
    }

    // MARK: - Waveform

    private var waveformView: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(MacTheme.Colors.chartSurface)

// swiftlint:disable:next identifier_name
            GeometryReader { g in
                let data = waveformData
                if data.isEmpty {
                    Text(waveformPlaceholder)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .foregroundStyle(MacTheme.Colors.labelSecondary)
                } else if data.count > 1 {
                    let padding: CGFloat = 4
// swiftlint:disable:next identifier_name
                    let w = g.size.width - padding * 2
// swiftlint:disable:next identifier_name
                    let h = g.size.height - padding * 2

                    let rawMin = data.min() ?? 0
                    let rawMax = data.max() ?? 1
                    let rangePad = (rawMax - rawMin) * 0.1
                    let minVal = rawMin - rangePad
                    let maxVal = rawMax + rangePad
                    let range = maxVal - minVal == 0 ? 1 : maxVal - minVal

                    let stepX = w / CGFloat(data.count - 1)
                    let points: [CGPoint] = data.enumerated().map { i, val in
                        let normalizedVal = CGFloat((val - minVal) / range)
                        let y = padding + h - (normalizedVal * h)
                        let x = padding + CGFloat(i) * stepX
                        return CGPoint(x: x, y: y)
                    }

                    let lineColor = thresholdColor(ms: data.last ?? 0)

                    // Subtle grid lines at 25/50/75%
                    ForEach([0.25, 0.5, 0.75], id: \.self) { frac in
                        Path { path in
                            let y = padding + h - (CGFloat(frac) * h)
                            path.move(to: CGPoint(x: padding, y: y))
                            path.addLine(to: CGPoint(x: padding + w, y: y))
                        }
                        .stroke(MacTheme.Colors.chartGridline, lineWidth: 0.5)
                    }

                    // Gradient fill below line
                    Path { path in
                        addCatmullRomPath(to: &path, points: points)
// swiftlint:disable:next force_unwrapping
                        path.addLine(to: CGPoint(x: points.last!.x, y: padding + h))
// swiftlint:disable:next force_unwrapping
                        path.addLine(to: CGPoint(x: points.first!.x, y: padding + h))
                        path.closeSubpath()
                    }
                    .fill(
                        LinearGradient(
                            colors: [lineColor.opacity(0.30), lineColor.opacity(0.0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    // Line stroke
                    Path { path in
                        addCatmullRomPath(to: &path, points: points)
                    }
                    .stroke(lineColor, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                    .shadow(color: lineColor.opacity(0.5), radius: 5)

                    // Pulse node at rightmost point — use the line color so it
                    // remains visible on the light-mode chart well too.
                    if let last = points.last {
                        Circle()
                            .fill(lineColor)
                            .frame(width: 4, height: 4)
                            .position(x: last.x, y: last.y)

                        Circle()
                            .stroke(lineColor, lineWidth: 1)
                            .frame(width: 9, height: 9)
                            .position(x: last.x, y: last.y)
                            .shadow(color: lineColor.opacity(0.6), radius: 4)
                    }
                }
            }
        }
        .frame(height: 60)
        // Animation removed — was causing layout loops inside parent containers
        .accessibilityLabel(waveformData.isEmpty ? waveformPlaceholder : "Latency waveform chart")
    }

    // MARK: - Gradient Legend

    private var gradientLegend: some View {
        VStack(spacing: 2) {
// swiftlint:disable:next identifier_name
            GeometryReader { g in
// swiftlint:disable:next identifier_name
                let w = g.size.width
                LinearGradient(
                    stops: [
                        .init(color: MacTheme.Colors.success, location: 0),
                        .init(color: MacTheme.Colors.success, location: 0.15),
                        .init(color: MacTheme.Colors.info, location: 0.30),
                        .init(color: MacTheme.Colors.info, location: 0.45),
                        .init(color: MacTheme.Colors.warning, location: 0.60),
                        .init(color: MacTheme.Colors.warning, location: 0.75),
                        .init(color: MacTheme.Colors.error, location: 0.90),
                        .init(color: MacTheme.Colors.error, location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: 2)
                .clipShape(Capsule())
                .frame(width: w)
            }
            .frame(height: 2)

            HStack {
                Text("<5ms")
                Spacer()
                Text("5\u{2013}20ms")
                Spacer()
                Text("20\u{2013}50ms")
                Spacer()
                Text(">50ms")
            }
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(MacTheme.Colors.labelQuaternary)
        }
    }

    // MARK: - Sub-views

    private func statCell(value: String?, label: String, ms: Double?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value ?? "\u{2014}")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(thresholdColor(ms: ms ?? 0))
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(MacTheme.Colors.labelSecondary)
                .tracking(1)
        }
    }

// swiftlint:disable:next identifier_name
    private func formatMs(_ v: Double?) -> String? {
        v.map { String(format: $0 < 10 ? "%.1fms" : "%.0fms", $0) }
    }

    private func thresholdColor(ms: Double) -> Color {
        switch ms {
        case ..<5:   return MacTheme.Colors.success
        case 5..<20: return MacTheme.Colors.info
        case 20..<50: return MacTheme.Colors.warning
        default:     return MacTheme.Colors.error
        }
    }

    // MARK: - Catmull-Rom

    private func addCatmullRomPath(to path: inout Path, points: [CGPoint]) {
        guard points.count >= 2 else { return }
        path.move(to: points[0])

        if points.count == 2 {
            path.addLine(to: points[1])
            return
        }

        for i in 0..<(points.count - 1) {
            let p0 = i > 0 ? points[i - 1] : points[i]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = i + 2 < points.count ? points[i + 2] : points[i + 1]

            let cp1 = CGPoint(
                x: p1.x + (p2.x - p0.x) / 6,
                y: p1.y + (p2.y - p0.y) / 6
            )
            let cp2 = CGPoint(
                x: p2.x - (p3.x - p1.x) / 6,
                y: p2.y - (p3.y - p1.y) / 6
            )
            path.addCurve(to: p2, control1: cp1, control2: cp2)
        }
    }

}
