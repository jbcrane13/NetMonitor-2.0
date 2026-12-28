import Testing
import Foundation
import CoreLocation
import NetMonitorCore
@testable import NetMonitor_iOS

// MARK: - Mock WiFiInfoService

private final class MockHeatmapWiFiInfoService: WiFiInfoServiceProtocol, @unchecked Sendable {
    var currentWiFi: WiFiInfo?
    var isLocationAuthorized: Bool = true
    var authorizationStatus: CLAuthorizationStatus = .authorizedWhenInUse
    var stubbedFetchResult: WiFiInfo?
    var fetchCount = 0
    /// What happens while the Wi-Fi is read.
    var whileReading: () -> Void = {}

    func requestLocationPermission() {}
    func refreshWiFiInfo() {}

    func fetchCurrentWiFi() async -> WiFiInfo? {
        fetchCount += 1
        whileReading()
        return stubbedFetchResult
    }
}

// MARK: - Mock SpeedTestService

private final class MockHeatmapSpeedTestService: SpeedTestServiceProtocol, @unchecked Sendable {
    var downloadSpeed: Double = 0
    var uploadSpeed: Double = 0
    var peakDownloadSpeed: Double = 0
    var peakUploadSpeed: Double = 0
    var latency: Double = 0
    var jitter: Double = 0
    var isRunning: Bool = false
    var phase: SpeedTestPhase = .idle
    var progress: Double = 0
    var errorMessage: String?
    var duration: TimeInterval = 10
    var selectedServer: SpeedTestServer?

    var stubbedResult: SpeedTestData?
    var shouldThrow = false
    /// What happens while the test runs.
    var whileRunning: () -> Void = {}

    func startTest() async throws -> SpeedTestData {
        whileRunning()
        if shouldThrow {
            throw URLError(.notConnectedToInternet)
        }
        return stubbedResult ?? SpeedTestData(downloadSpeed: 100, uploadSpeed: 50, latency: 15)
    }

    func stopTest() {}
}

// MARK: - Mock PingService for Heatmap

private final class MockHeatmapPingService: PingServiceProtocol, @unchecked Sendable {
    var mockResults: [PingResult] = []
    private(set) var pingedHosts: [String] = []

    func ping(host: String, count: Int, timeout: TimeInterval) async -> AsyncStream<PingResult> {
        pingedHosts.append(host)
        let results = mockResults
        return AsyncStream { continuation in
            for result in results { continuation.yield(result) }
            continuation.finish()
        }
    }

    func stop() async {}

    func calculateStatistics(_ results: [PingResult], requestedCount: Int?) async -> PingStatistics? {
        return nil
    }
}

/// The router a test's measurements are told about. A test changes it between measurements or in a fake service.
private final class FakeRouter: @unchecked Sendable {
    var address: String?
    init(_ address: String?) { self.address = address }
}

/// Gives the router's addresses in turn, one per lookup.
private final class ScriptedRouter: @unchecked Sendable {
    private var addresses: [String]
    init(_ addresses: [String]) { self.addresses = addresses }
    func next() -> String? { addresses.isEmpty ? nil : addresses.removeFirst() }
}

// MARK: - IOSHeatmapServiceTests

@MainActor
struct IOSHeatmapServiceMeasurementTests {

    private func makeSUT(
        wifiInfo: WiFiInfo? = nil,
        speedResult: SpeedTestData? = nil,
        speedThrows: Bool = false,
        pingResults: [PingResult] = [],
        router: @escaping @Sendable () -> String? = { "192.0.2.1" }
    ) -> (IOSHeatmapService, MockHeatmapWiFiInfoService, MockHeatmapSpeedTestService, MockHeatmapPingService) {
        let wifi = MockHeatmapWiFiInfoService()
        wifi.stubbedFetchResult = wifiInfo
        let speed = MockHeatmapSpeedTestService()
        speed.stubbedResult = speedResult
        speed.shouldThrow = speedThrows
        let ping = MockHeatmapPingService()
        ping.mockResults = pingResults
        let service = IOSHeatmapService(
            wifiInfoService: wifi,
            shortcutsProvider: NoShortcutsProvider(),
            speedTestService: speed,
            pingService: ping,
            routerAddress: router
        )
        return (service, wifi, speed, ping)
    }

    private func sampleWiFiInfo() -> WiFiInfo {
        WiFiInfo(
            ssid: "TestNet",
            bssid: "AA:BB:CC:DD:EE:FF",
            signalStrength: 80,
            signalDBm: -55,
            channel: 36,
            frequency: "5180 MHz",
            band: .band5GHz,
            securityType: "WPA3",
            noiseLevel: -90,
            linkSpeed: 866
        )
    }

    // MARK: - takeMeasurement (passive scan)

    @Test("Passive measurement returns point with RSSI from WiFi data")
    func passiveMeasurementReturnsRSSI() async {
        let wifi = sampleWiFiInfo()
        let (service, _, _, _) = makeSUT(wifiInfo: wifi)
        let point = await service.takeMeasurement(at: 0.5, floorPlanY: 0.7)
        #expect(point.rssi == -55)
        #expect(point.floorPlanX == 0.5)
        #expect(point.floorPlanY == 0.7)
    }

    @Test("Passive measurement populates SSID and BSSID")
    func passiveMeasurementPopulatesSSID() async {
        let (service, _, _, _) = makeSUT(wifiInfo: sampleWiFiInfo())
        let point = await service.takeMeasurement(at: 0, floorPlanY: 0)
        #expect(point.ssid == "TestNet")
        #expect(point.bssid == "AA:BB:CC:DD:EE:FF")
    }

    @Test("Passive measurement populates channel and band")
    func passiveMeasurementPopulatesChannelAndBand() async {
        let (service, _, _, _) = makeSUT(wifiInfo: sampleWiFiInfo())
        let point = await service.takeMeasurement(at: 0, floorPlanY: 0)
        #expect(point.channel == 36)
        #expect(point.band == .band5GHz)
    }

    @Test("Passive measurement computes SNR from RSSI and noise floor")
    func passiveMeasurementComputesSNR() async {
        let (service, _, _, _) = makeSUT(wifiInfo: sampleWiFiInfo())
        let point = await service.takeMeasurement(at: 0, floorPlanY: 0)
        // SNR = rssi - noiseFloor = -55 - (-90) = 35
        #expect(point.snr == 35)
    }

    @Test("Passive measurement has nil speed and latency fields")
    func passiveMeasurementHasNilSpeedFields() async {
        let (service, _, _, _) = makeSUT(wifiInfo: sampleWiFiInfo())
        let point = await service.takeMeasurement(at: 0, floorPlanY: 0)
        #expect(point.downloadSpeed == nil)
        #expect(point.uploadSpeed == nil)
        #expect(point.latency == nil)
    }

    @Test("Passive measurement defaults RSSI to -100 when WiFi data is nil")
    func passiveMeasurementDefaultsRSSIWhenNil() async {
        let (service, _, _, _) = makeSUT(wifiInfo: nil)
        let point = await service.takeMeasurement(at: 0, floorPlanY: 0)
        #expect(point.rssi == -100)
        #expect(point.ssid == nil)
    }

    // MARK: - takeActiveMeasurement

    @Test("Active measurement includes speed test results")
    func activeMeasurementIncludesSpeedTest() async {
        let speedData = SpeedTestData(downloadSpeed: 200, uploadSpeed: 80, latency: 10)
        let pingResults = [
            PingResult(sequence: 1, host: "192.168.1.1", ttl: 64, time: 5.0),
            PingResult(sequence: 2, host: "192.168.1.1", ttl: 64, time: 7.0),
            PingResult(sequence: 3, host: "192.168.1.1", ttl: 64, time: 6.0),
        ]
        let (service, _, _, _) = makeSUT(
            wifiInfo: sampleWiFiInfo(),
            speedResult: speedData,
            pingResults: pingResults
        )
        let point = await service.takeActiveMeasurement(at: 0.3, floorPlanY: 0.4)
        #expect(point.downloadSpeed == 200)
        #expect(point.uploadSpeed == 80)
        // Average latency: (5 + 7 + 6) / 3 = 6.0
        #expect(point.latency == 6.0)
        #expect(point.rssi == -55)
    }

    @Test("Active measurement leaves speed nil when speed test throws")
    func activeMeasurementHandlesSpeedTestFailure() async {
        let (service, _, _, _) = makeSUT(
            wifiInfo: sampleWiFiInfo(),
            speedThrows: true,
            pingResults: [PingResult(sequence: 1, host: "gw", ttl: 64, time: 3.0)]
        )
        let point = await service.takeActiveMeasurement(at: 0, floorPlanY: 0)
        #expect(point.downloadSpeed == nil)
        #expect(point.uploadSpeed == nil)
        // Ping still works even when speed test fails
        #expect(point.latency == 3.0)
    }

    @Test("Active measurement returns nil latency when all pings timeout")
    func activeMeasurementNilLatencyOnTimeout() async {
        let timeoutPing = PingResult(sequence: 1, host: "gw", ttl: 0, time: 0, isTimeout: true)
        let (service, _, _, _) = makeSUT(
            wifiInfo: sampleWiFiInfo(),
            pingResults: [timeoutPing]
        )
        let point = await service.takeActiveMeasurement(at: 0, floorPlanY: 0)
        #expect(point.latency == nil)
    }

    /// The real wiring (#968); with no Wi-Fi router it pings nothing. The addresses are compared outside `#expect`, so the real router's never reaches a log.
    @Test func byDefaultAnActiveMeasurementPingsWiFisRouter() async {
        let ping = MockHeatmapPingService()
        let wifi = MockHeatmapWiFiInfoService()
        let service = IOSHeatmapService(
            wifiInfoService: wifi, shortcutsProvider: NoShortcutsProvider(),
            speedTestService: MockHeatmapSpeedTestService(), pingService: ping
        )

        _ = await service.takeActiveMeasurement(at: 0, floorPlanY: 0)

        #expect(wifi.fetchCount == 1)
        let pingedTheRouter = ping.pingedHosts == [NetworkUtilities.detectWiFiRouter()].compactMap(\.self)
        #expect(pingedTheRouter)
    }

    @Test func eachActiveMeasurementPingsTheRouterOfThatMoment() async {
        let router = FakeRouter("192.0.2.1")
        let (service, _, _, ping) = makeSUT(
            pingResults: [PingResult(sequence: 1, host: "router", ttl: 64, time: 8)], router: { router.address }
        )

        #expect(await service.takeActiveMeasurement(at: 0, floorPlanY: 0).latency == 8)
        router.address = "198.51.100.1"
        _ = await service.takeActiveMeasurement(at: 0, floorPlanY: 0)

        #expect(ping.pingedHosts == ["192.0.2.1", "198.51.100.1"])
    }

    /// The Wi-Fi reading is then of another network than the router.
    @Test func aRouterThatChangesDuringTheSpeedTestIsNotPinged() async {
        let router = FakeRouter("192.0.2.1")
        let (service, _, speed, ping) = makeSUT(
            pingResults: [PingResult(sequence: 1, host: "router", ttl: 64, time: 8)], router: { router.address }
        )
        speed.whileRunning = { router.address = "198.51.100.1" }

        let point = await service.takeActiveMeasurement(at: 0, floorPlanY: 0)

        #expect(ping.pingedHosts.isEmpty)
        #expect(point.latency == nil)
        #expect(point.downloadSpeed == 100)
        #expect(point.uploadSpeed == 50)
    }

    /// The phone can join another network while a Shortcut reads the old one.
    @Test func aRouterThatChangesDuringTheWiFiReadingIsNotPinged() async {
        let router = FakeRouter("192.0.2.1")
        let (service, wifi, _, ping) = makeSUT(
            pingResults: [PingResult(sequence: 1, host: "router", ttl: 64, time: 8)], router: { router.address }
        )
        wifi.whileReading = { router.address = "198.51.100.1" }

        let point = await service.takeActiveMeasurement(at: 0, floorPlanY: 0)

        #expect(wifi.fetchCount == 1)
        #expect(ping.pingedHosts.isEmpty)
        #expect(point.latency == nil)
        #expect(point.downloadSpeed == 100)
        #expect(point.uploadSpeed == 50)
    }

    /// The Wi-Fi reading is then of the network in between.
    @Test func aRouterThatChangesDuringTheReadingAndBackDuringTheSpeedTestIsNotPinged() async {
        let router = FakeRouter("192.0.2.1")
        let (service, wifi, speed, ping) = makeSUT(
            pingResults: [PingResult(sequence: 1, host: "router", ttl: 64, time: 8)], router: { router.address }
        )
        wifi.whileReading = { router.address = "198.51.100.1" }
        speed.whileRunning = { router.address = "192.0.2.1" }

        let point = await service.takeActiveMeasurement(at: 0, floorPlanY: 0)

        #expect(wifi.fetchCount == 1)
        #expect(ping.pingedHosts.isEmpty)
        #expect(point.latency == nil)
    }

    /// Only the checked address is pinged.
    @Test func aRouterThatChangesAfterTheLastReadPingsTheCheckedRouterNotTheNewOne() async {
        let router = ScriptedRouter(["192.0.2.1", "192.0.2.1", "192.0.2.1", "198.51.100.1"])
        let (service, _, _, ping) = makeSUT(
            pingResults: [PingResult(sequence: 1, host: "router", ttl: 64, time: 8)], router: { router.next() }
        )

        #expect(await service.takeActiveMeasurement(at: 0, floorPlanY: 0).latency == 8)
        #expect(ping.pingedHosts == ["192.0.2.1"])
    }

    @Test func withNoKnownRouterAnActiveMeasurementPingsNothingAndKeepsTheSpeeds() async {
        let (service, _, _, ping) = makeSUT(router: { nil })

        let point = await service.takeActiveMeasurement(at: 0, floorPlanY: 0)

        #expect(ping.pingedHosts.isEmpty)
        #expect(point.latency == nil)
        #expect(point.downloadSpeed == 100)
        #expect(point.uploadSpeed == 50)
    }

    // MARK: - Frequency parsing

    @Test("Passive measurement parses frequency string to Double")
    func frequencyParsing() async {
        let (service, _, _, _) = makeSUT(wifiInfo: sampleWiFiInfo())
        let point = await service.takeMeasurement(at: 0, floorPlanY: 0)
        #expect(point.frequency == 5180)
    }

    // MARK: - Link speed

    @Test("Passive measurement converts linkSpeed Double to Int")
    func linkSpeedConversion() async {
        let (service, _, _, _) = makeSUT(wifiInfo: sampleWiFiInfo())
        let point = await service.takeMeasurement(at: 0, floorPlanY: 0)
        #expect(point.linkSpeed == 866)
    }
}
