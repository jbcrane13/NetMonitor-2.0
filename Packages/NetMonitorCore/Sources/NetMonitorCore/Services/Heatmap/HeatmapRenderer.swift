import CoreGraphics
import Foundation

// MARK: - HeatmapRenderer

public struct HeatmapRenderer: Sendable {

    // MARK: - Configuration

    public struct Configuration: Sendable, Equatable {
        public var powerParameter: Double
        public var gridWidth: Int
        public var gridHeight: Int
        public var opacity: Double

        public init(
            powerParameter: Double = 2.0,
            gridWidth: Int = 200,
            gridHeight: Int = 200,
            opacity: Double = 0.7
        ) {
            self.powerParameter = powerParameter
            self.gridWidth = gridWidth
            self.gridHeight = gridHeight
            self.opacity = opacity
        }
    }

    public let configuration: Configuration

    /// Reach of a measurement in normalized plan coordinates: cells farther than this from every
    /// point are drawn transparent, and are outside the surveyed area (#455).
    public static let falloffRadius = 0.15

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    // MARK: - IDW Interpolation

    public func interpolateGrid(
        points: [MeasurementPoint],
        visualization: HeatmapVisualization,
        width: Int? = nil,
        height: Int? = nil
    ) -> [[Double]] {
        let gridW = width ?? configuration.gridWidth
        let gridH = height ?? configuration.gridHeight

        let validPoints: [(x: Double, y: Double, value: Double)] = points.compactMap { point in
            guard let value = visualization.extractValue(from: point) else { return nil }
            return (x: point.floorPlanX, y: point.floorPlanY, value: value)
        }

        guard !validPoints.isEmpty else {
            return Array(repeating: Array(repeating: 0, count: gridW), count: gridH)
        }

        let power = configuration.powerParameter
        var grid = Array(repeating: Array(repeating: 0.0, count: gridW), count: gridH)

        for row in 0 ..< gridH {
            let ny = Double(row) / max(Double(gridH - 1), 1)
            for col in 0 ..< gridW {
                let nx = Double(col) / max(Double(gridW - 1), 1)
                grid[row][col] = idwValue(
                    x: nx, y: ny,
                    points: validPoints,
                    power: power
                )
            }
        }

        return grid
    }

    // MARK: - Color Mapping

    public func colorForValue(
        _ value: Double,
        visualization: HeatmapVisualization,
        colorScheme: HeatmapColorScheme = .thermal
    ) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let range = visualization.valueRange
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        var normalized: Double
        if visualization.isHigherBetter {
            normalized = (clamped - range.lowerBound) / (range.upperBound - range.lowerBound)
        } else {
            normalized = 1.0 - (clamped - range.lowerBound) / (range.upperBound - range.lowerBound)
        }

        // Apply a contrast-enhancing S-curve for signal-based visualizations
        // to spread the perceptually important mid-range across more colors.
        if visualization == .signalStrength || visualization == .signalToNoise {
            normalized = contrastCurve(normalized)
        }

        let alpha = UInt8(configuration.opacity * 255)

        switch colorScheme {
        case .thermal:
            return thermalGradient(t: normalized, alpha: alpha)
        case .stoplight:
            return stoplightGradient(t: normalized, alpha: alpha)
        case .plasma:
            return plasmaGradient(t: normalized, alpha: alpha)
        case .wifiman:
            // Green (strong signal, t≈1) → yellow → red (weak signal, t≈0)
            return wifimanGradient(t: normalized, alpha: alpha)
        }
    }

    // MARK: - Rendering

    public func render(
        points: [MeasurementPoint],
        visualization: HeatmapVisualization,
        colorScheme: HeatmapColorScheme = .thermal
    ) -> CGImage? {
        let grid = interpolateGrid(points: points, visualization: visualization)
        let gridW = configuration.gridWidth
        let gridH = configuration.gridHeight

        guard gridW > 0, gridH > 0 else { return nil }

        // Pre-compute point positions for distance-based alpha falloff
        let pointPositions = points.compactMap { point -> (x: Double, y: Double)? in
            guard visualization.extractValue(from: point) != nil else { return nil }
            return (x: point.floorPlanX, y: point.floorPlanY)
        }

        var pixelData = [UInt8](repeating: 0, count: gridW * gridH * 4)

        for row in 0 ..< gridH {
            let ny = Double(row) / max(Double(gridH - 1), 1)
            for col in 0 ..< gridW {
                let nx = Double(col) / max(Double(gridW - 1), 1)
                let value = grid[row][col]
                var color = colorForValue(value, visualization: visualization, colorScheme: colorScheme)

                // Compute distance to nearest measurement point
                let minDist = pointPositions.reduce(Double.greatestFiniteMagnitude) { best, pt in
                    let dx = nx - pt.x
                    let dy = ny - pt.y
                    return min(best, (dx * dx + dy * dy).squareRoot())
                }

                // Fade alpha based on distance from nearest point
                if minDist > Self.falloffRadius {
                    color.a = 0
                } else if minDist > Self.falloffRadius * 0.5 {
                    let fadeT = (minDist - Self.falloffRadius * 0.5) / (Self.falloffRadius * 0.5)
                    color.a = UInt8(Double(color.a) * (1.0 - fadeT))
                }

                let offset = (row * gridW + col) * 4
                // `premultipliedLast` means the colours are already multiplied by the alpha (#1270).
                let alpha = Int(color.a)
                pixelData[offset] = UInt8((Int(color.r) * alpha + 127) / 255)
                pixelData[offset + 1] = UInt8((Int(color.g) * alpha + 127) / 255)
                pixelData[offset + 2] = UInt8((Int(color.b) * alpha + 127) / 255)
                pixelData[offset + 3] = color.a
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixelData,
            width: gridW,
            height: gridH,
            bitsPerComponent: 8,
            bytesPerRow: gridW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        return context.makeImage()
    }

    // MARK: - Contrast Curve

    /// Smooth S-curve that steepens transitions in the 0.3-0.7 range so
    /// nearby signal values map to visually distinct colors.
    /// Keeps 0->0 and 1->1 but spreads the mid-range across more of the gradient.
    private func contrastCurve(_ fraction: Double) -> Double {
        // Logistic sigmoid centered at 0.5
        let k = 5.0  // steepness — higher = more contrast in the mid-range
        let raw = 1.0 / (1.0 + exp(-k * (fraction - 0.5)))
        // Normalize so f(0)=0 and f(1)=1
        let low = 1.0 / (1.0 + exp(-k * (0.0 - 0.5)))
        let high = 1.0 / (1.0 + exp(-k * (1.0 - 0.5)))
        return (raw - low) / (high - low)
    }

    // MARK: - Private IDW

    private func idwValue(
        x: Double,
        y: Double,
        points: [(x: Double, y: Double, value: Double)],
        power: Double
    ) -> Double {
        var weightedSum = 0.0
        var totalWeight = 0.0

        for point in points {
            let dx = x - point.x
            let dy = y - point.y
            let distSquared = dx * dx + dy * dy

            if distSquared < 1e-10 {
                return point.value
            }

            let dist = distSquared.squareRoot()
            let weight = 1.0 / pow(dist, power)
            weightedSum += weight * point.value
            totalWeight += weight
        }

        guard totalWeight > 0 else { return 0 }
        return weightedSum / totalWeight
    }

    // MARK: - Gradient Functions

    /// Thermal: Blue → Cyan → Green → Yellow → Red
    /// Standard network heatmap gradient used by NetSpot and similar tools.
    private func thermalGradient(t fraction: Double, alpha: UInt8) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let clamped = min(max(fraction, 0), 1)
        let red: Double
        let green: Double
        let blue: Double

        if clamped < 0.25 {
            // Blue → Cyan
            let local = clamped / 0.25
            red = 0
            green = local
            blue = 1.0
        } else if clamped < 0.5 {
            // Cyan → Green
            let local = (clamped - 0.25) / 0.25
            red = 0
            green = 1.0
            blue = 1.0 - local
        } else if clamped < 0.75 {
            // Green → Yellow
            let local = (clamped - 0.5) / 0.25
            red = local
            green = 1.0
            blue = 0
        } else {
            // Yellow → Red
            let local = (clamped - 0.75) / 0.25
            red = 1.0
            green = 1.0 - local
            blue = 0
        }

        return (r: UInt8(red * 255), g: UInt8(green * 255), b: UInt8(blue * 255), a: alpha)
    }

    /// Stoplight: Red → Orange → Yellow → Green
    /// Intuitive traffic-light gradient.
    private func stoplightGradient(t fraction: Double, alpha: UInt8) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let clamped = min(max(fraction, 0), 1)
        let red: Double
        let green: Double
        let blue: Double = 0

        if clamped < 0.33 {
            // Red → Orange
            let local = clamped / 0.33
            red = 1.0
            green = 0.4 * local
        } else if clamped < 0.66 {
            // Orange → Yellow
            let local = (clamped - 0.33) / 0.33
            red = 1.0
            green = 0.4 + 0.6 * local
        } else {
            // Yellow → Green
            let local = (clamped - 0.66) / 0.34
            red = 1.0 - local
            green = 0.6 + 0.4 * local
        }

        return (r: UInt8(red * 255), g: UInt8(green * 255), b: UInt8(blue * 255), a: alpha)
    }

    /// Plasma: Indigo → Purple → Red → Orange → Yellow
    /// Scientific color map with high perceptual contrast.
    private func plasmaGradient(t fraction: Double, alpha: UInt8) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let clamped = min(max(fraction, 0), 1)
        let red: Double
        let green: Double
        let blue: Double

        if clamped < 0.25 {
            // Dark indigo → Purple
            let local = clamped / 0.25
            red = 0.05 + 0.35 * local
            green = 0.01 + 0.01 * local
            blue = 0.2 + 0.3 * local
        } else if clamped < 0.5 {
            // Purple → Red
            let local = (clamped - 0.25) / 0.25
            red = 0.4 + 0.55 * local
            green = 0.02 + 0.08 * local
            blue = 0.5 - 0.45 * local
        } else if clamped < 0.75 {
            // Red → Orange
            let local = (clamped - 0.5) / 0.25
            red = 0.95 + 0.05 * local
            green = 0.1 + 0.4 * local
            blue = 0.05 - 0.05 * local
        } else {
            // Orange → Yellow
            let local = (clamped - 0.75) / 0.25
            red = 1.0
            green = 0.5 + 0.5 * local
            blue = local * 0.1
        }

        return (r: UInt8(red * 255), g: UInt8(green * 255), b: UInt8(blue * 255), a: alpha)
    }

    /// WiFiman-style gradient: green (t=1, strong signal) → yellow → red (t=0, weak signal).
    private func wifimanGradient(t fraction: Double, alpha: UInt8) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let clamped = min(max(fraction, 0), 1)
        let red: Double
        let green: Double
        if clamped < 0.5 {
            // Red → Yellow (t: 0→0.5)
            red = 1.0
            green = clamped * 2.0
        } else {
            // Yellow → Green (t: 0.5→1.0)
            red = 1.0 - (clamped - 0.5) * 2.0
            green = 1.0
        }
        return (r: UInt8(red * 255), g: UInt8(green * 255), b: 0, a: alpha)
    }

    // MARK: - Static Convenience

    /// Renders a heatmap using a temporary renderer sized to the given floor plan dimensions.
    /// Grid resolution is clamped to the floor plan size for accurate pixel mapping.
    public static func render(
        points: [MeasurementPoint],
        floorPlanWidth: Int,
        floorPlanHeight: Int,
        visualization: HeatmapVisualization,
        colorScheme: HeatmapColorScheme = .thermal
    ) -> CGImage? {
        let config = Configuration(
            gridWidth: min(floorPlanWidth, 512),
            gridHeight: min(floorPlanHeight, 512)
        )
        return HeatmapRenderer(configuration: config).render(
            points: points,
            visualization: visualization,
            colorScheme: colorScheme
        )
    }
}
