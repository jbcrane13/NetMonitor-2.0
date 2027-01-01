import Testing
import Foundation
@testable import NetMonitorCore

/// A measurement with no Wi-Fi signal reading is flagged at capture, so the heatmap advisor can
/// leave it out (#455).
@Suite("WiFiMeasurementEngine readings")
struct WiFiMeasurementReadingTests {
    @Test func aMeasurementWithNoReadingIsFlaggedAndARealOneIsNot() async {
        let none = await WiFiMeasurementEngine(
            wifiService: MockWiFiInfoService(),
            speedTestService: MockSpeedTestService(),
            pingService: MockPingService()
        )
        let wifi = WiFiInfo(
            ssid: "TestNetwork", bssid: "AA:BB:CC:DD:EE:FF", signalStrength: nil, signalDBm: -61, channel: 6,
            frequency: nil, band: .band2_4GHz, securityType: "WPA2", noiseLevel: -90, linkSpeed: nil
        )
        let measured = await WiFiMeasurementEngine(
            wifiService: MockWiFiInfoService(stubbedWiFiInfo: wifi),
            speedTestService: MockSpeedTestService(),
            pingService: MockPingService()
        )

        let missing = await none.takeMeasurement(at: 0.5, floorPlanY: 0.5)
        let reading = await measured.takeMeasurement(at: 0.5, floorPlanY: 0.5)

        #expect(missing.rssi == -100)
        #expect(missing.rssiUnavailable == true)
        #expect(reading.rssi == -61)
        #expect(reading.rssiUnavailable == nil)
    }

    /// Wi-Fi on but not joined: macOS gives 0 for the signal and the noise (#1236).
    @Test(arguments: [false, true])
    func wiFiThatHasNotJoinedANetworkIsNoReading(active: Bool) async {
        let unjoined = WiFiInfo(
            ssid: "Unknown", signalStrength: 0, signalDBm: 0, channel: 6, frequency: "2437", band: .band2_4GHz, noiseLevel: 0
        )
        let engine = await WiFiMeasurementEngine(
            wifiService: MockWiFiInfoService(stubbedWiFiInfo: unjoined), speedTestService: MockSpeedTestService(),
            pingService: MockPingService(), routerAddress: { nil }
        )

        let point = active ? await engine.takeActiveMeasurement(at: 0.5, floorPlanY: 0.5) : await engine.takeMeasurement(at: 0.5, floorPlanY: 0.5)

        #expect(point.rssi == -100 && point.rssiUnavailable == true)
        #expect(point.noiseFloor == nil && point.snr == nil, "the 0 noise is no reading either")
        #expect(point.ssid == nil && point.channel == nil && point.frequency == nil && point.band == nil)
        #expect(point.downloadSpeed == (active ? 100 : nil) && point.uploadSpeed == (active ? 50 : nil))
    }

    /// macOS gives 0 for a noise it can't read (#1254).
    @Test(arguments: [false, true])
    func aNoiseOfZeroIsNotSavedAndTheSignalIs(active: Bool) async {
        let engine = await WiFiMeasurementEngine(
            wifiService: MockWiFiInfoService(stubbedWiFiInfo: WiFiInfo(ssid: "TestNet", signalDBm: -55, channel: 6, noiseLevel: 0)),
            speedTestService: MockSpeedTestService(), pingService: MockPingService(), routerAddress: { nil }
        )

        let point = active ? await engine.takeActiveMeasurement(at: 0.5, floorPlanY: 0.5) : await engine.takeMeasurement(at: 0.5, floorPlanY: 0.5)

        #expect(point.noiseFloor == nil)
        #expect(point.snr == nil)
        #expect(point.rssi == -55 && point.rssiUnavailable == nil && point.ssid == "TestNet" && point.channel == 6)
    }

    @Test func aPointSavedBeforeTheFlagDecodesAsMeasured() throws {
        let json = #"{"id":"\#(UUID())","timestamp":0,"floorPlanX":0.5,"floorPlanY":0.5,"rssi":-61}"#

        let point = try JSONDecoder().decode(MeasurementPoint.self, from: Data(json.utf8))

        #expect(point.rssiUnavailable == nil)
    }
}

/// Points saved with a noise of 0, which was never read (#1254).
@Suite("Heatmap points saved with a noise of 0 (#1254)")
struct HeatmapUnreadNoiseTests {
    private let old = MeasurementPoint(floorPlanX: 0.3, floorPlanY: 0.5, rssi: -55, noiseFloor: 0, snr: -55)
    /// From a Mac that hadn't joined a network, before #1236.
    private let unjoined = MeasurementPoint(floorPlanX: 0.7, floorPlanY: 0.5, rssi: 0, noiseFloor: 0, snr: 0)

    @Test(arguments: [HeatmapVisualization.signalToNoise, .noiseFloor])
    func theyAreOnNeitherNoiseMap(map: HeatmapVisualization) {
        #expect(map.extractValue(from: old) == nil)
        #expect(map.extractValue(from: unjoined) == nil)
        #expect(!map.hasData(in: [old, unjoined]))
    }

    @Test func theyKeepTheirSignal() {
        #expect(HeatmapVisualization.signalStrength.extractValue(from: old) == -55)
        #expect(HeatmapVisualization.signalStrength.extractValue(from: unjoined) == 0)
    }

    @Test func aPointWithoutASignalReadingHasNoSNRButKeepsItsNoise() {
        let unread = MeasurementPoint(rssi: -100, noiseFloor: -95, snr: -5)
        #expect(HeatmapVisualization.signalToNoise.extractValue(from: unread) == nil)
        #expect(HeatmapVisualization.noiseFloor.extractValue(from: unread) == -95)
    }

    @Test func savingThemAgainKeepsTheirNumbers() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).netmonsurvey")
        defer { try? FileManager.default.removeItem(at: file) }
        let plan = FloorPlan(imageData: Data([0x89]), widthMeters: 10, heightMeters: 10, pixelWidth: 100, pixelHeight: 100)
        try ProjectSaveLoadManager().save(project: SurveyProject(name: "Old", floorPlan: plan, measurementPoints: [old, unjoined]), to: file)
        try ProjectSaveLoadManager().save(project: ProjectSaveLoadManager().load(from: file), to: file)

        let points = try ProjectSaveLoadManager().load(from: file).measurementPoints
        #expect(points.map(\.rssi) == [-55, 0] && points.map(\.noiseFloor) == [0, 0] && points.map(\.snr) == [-55, 0])
    }
}
