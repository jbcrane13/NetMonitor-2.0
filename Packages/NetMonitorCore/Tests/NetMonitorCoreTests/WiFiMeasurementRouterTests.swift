import Foundation
import Testing
@testable import NetMonitorCore

/// The router a test's measurements are told about. A test changes it between measurements, never during one.
private final class FakeRouter: @unchecked Sendable {
    var address: String?
    init(_ address: String?) { self.address = address }
}

/// An Active measurement's latency is the current router's (#968).
@Suite("Wi-Fi measurement router (#968)")
struct WiFiMeasurementRouterTests {
    private let pingService = MockPingService()

    init() {
        pingService.stubbedResults = [PingResult(sequence: 0, host: "router", ttl: 64, time: 8)]
    }

    /// The real wiring. The addresses are compared outside `#expect`, so the real router's never reaches a log.
    @Test func byDefaultItPingsTheRouterThisDeviceUses() async {
        let engine = await WiFiMeasurementEngine(
            wifiService: MockWiFiInfoService(), speedTestService: MockSpeedTestService(), pingService: pingService
        )

        _ = await engine.takeActiveMeasurement(at: 0.5, floorPlanY: 0.5)

        let pingedTheRouter = pingService.lastPingedHost == NetworkUtilities.detectRoutedGateway()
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

    @Test func withNoKnownRouterItPingsNothingAndKeepsTheSpeeds() async {
        let point = await engine(FakeRouter(nil)).takeActiveMeasurement(at: 0.5, floorPlanY: 0.5)

        #expect(pingService.pingCallCount == 0)
        #expect(point.latency == nil)
        #expect(point.downloadSpeed == 100)
        #expect(point.uploadSpeed == 50)
    }

    private func engine(_ router: FakeRouter) async -> WiFiMeasurementEngine {
        await WiFiMeasurementEngine(
            wifiService: MockWiFiInfoService(), speedTestService: MockSpeedTestService(), pingService: pingService,
            routerAddress: { router.address }
        )
    }
}
