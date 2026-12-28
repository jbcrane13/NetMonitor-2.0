import Foundation
import Testing
@testable import NetMonitorCore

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

/// An Active measurement's latency is the current router's (#968).
@Suite("Wi-Fi measurement router (#968)")
struct WiFiMeasurementRouterTests {
    private let pingService = MockPingService()

    init() {
        pingService.stubbedResults = [PingResult(sequence: 0, host: "router", ttl: 64, time: 8)]
    }

    /// The real wiring; with no Wi-Fi router it pings nothing. The addresses are compared outside `#expect`, so the real router's never reaches a log.
    @Test func byDefaultItPingsWiFisRouter() async {
        let engine = await WiFiMeasurementEngine(
            wifiService: MockWiFiInfoService(), speedTestService: MockSpeedTestService(), pingService: pingService
        )

        _ = await engine.takeActiveMeasurement(at: 0.5, floorPlanY: 0.5)

        let pingedTheRouter = pingService.lastPingedHost == NetworkUtilities.detectWiFiRouter()
        #expect(pingedTheRouter)
    }

    @Test func eachMeasurementPingsTheRouterOfThatMoment() async {
        let router = FakeRouter("192.0.2.1")
        let engine = await engine(router)

        #expect(await engine.takeActiveMeasurement(at: 0.5, floorPlanY: 0.5).latency == 8)
        #expect(pingService.lastPingedHost == "192.0.2.1")
        router.address = "198.51.100.1"
        _ = await engine.takeActiveMeasurement(at: 0.5, floorPlanY: 0.5)

        #expect(pingService.lastPingedHost == "198.51.100.1")
        #expect(pingService.pingCallCount == 2)
    }

    /// The Wi-Fi reading is then of another network than the router.
    @Test func aRouterThatChangesDuringTheSpeedTestIsNotPinged() async {
        let router = FakeRouter("192.0.2.1")
        let speedTest = MockSpeedTestService()
        await MainActor.run { speedTest.whileRunning = { router.address = "198.51.100.1" } }

        let point = await engine(router, speedTest: speedTest).takeActiveMeasurement(at: 0.5, floorPlanY: 0.5)

        #expect(pingService.pingCallCount == 0)
        #expect(point.latency == nil)
        #expect(point.downloadSpeed == 100)
        #expect(point.uploadSpeed == 50)
    }

    /// The phone can join another network while a Shortcut reads the old one.
    @Test func aRouterThatChangesDuringTheWiFiReadingIsNotPinged() async {
        let router = FakeRouter("192.0.2.1")
        let wifi = await MockWiFiInfoService()
        await MainActor.run { wifi.whileReading = { router.address = "198.51.100.1" } }

        let point = await engine(router, wifi: wifi).takeActiveMeasurement(at: 0.5, floorPlanY: 0.5)

        #expect(pingService.pingCallCount == 0)
        #expect(point.latency == nil)
        #expect(point.downloadSpeed == 100)
        #expect(point.uploadSpeed == 50)
    }

    /// The Wi-Fi reading is then of the network in between.
    @Test func aRouterThatChangesDuringTheReadingAndBackDuringTheSpeedTestIsNotPinged() async {
        let router = FakeRouter("192.0.2.1")
        let wifi = await MockWiFiInfoService()
        let speedTest = MockSpeedTestService()
        await MainActor.run {
            wifi.whileReading = { router.address = "198.51.100.1" }
            speedTest.whileRunning = { router.address = "192.0.2.1" }
        }

        let point = await engine(router, wifi: wifi, speedTest: speedTest).takeActiveMeasurement(at: 0.5, floorPlanY: 0.5)

        #expect(pingService.pingCallCount == 0)
        #expect(point.latency == nil)
    }

    /// Only the checked address is pinged.
    @Test func aRouterThatChangesAfterTheLastReadPingsTheCheckedRouterNotTheNewOne() async {
        let router = ScriptedRouter(["192.0.2.1", "192.0.2.1", "192.0.2.1", "198.51.100.1"])
        let engine = await WiFiMeasurementEngine(
            wifiService: MockWiFiInfoService(), speedTestService: MockSpeedTestService(), pingService: pingService,
            routerAddress: { router.next() }
        )

        #expect(await engine.takeActiveMeasurement(at: 0.5, floorPlanY: 0.5).latency == 8)
        #expect(pingService.pingCallCount == 1)
        #expect(pingService.lastPingedHost == "192.0.2.1")
    }

    @Test func withNoKnownRouterItPingsNothingAndKeepsTheSpeeds() async {
        let point = await engine(FakeRouter(nil)).takeActiveMeasurement(at: 0.5, floorPlanY: 0.5)

        #expect(pingService.pingCallCount == 0)
        #expect(point.latency == nil)
        #expect(point.downloadSpeed == 100)
        #expect(point.uploadSpeed == 50)
    }

    @MainActor private func engine(
        _ router: FakeRouter, wifi: MockWiFiInfoService? = nil, speedTest: MockSpeedTestService? = nil
    ) -> WiFiMeasurementEngine {
        WiFiMeasurementEngine(
            wifiService: wifi ?? MockWiFiInfoService(), speedTestService: speedTest ?? MockSpeedTestService(), pingService: pingService,
            routerAddress: { router.address }
        )
    }
}
