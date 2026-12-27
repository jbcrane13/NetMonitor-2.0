import Foundation
import Testing
@testable import NetMonitorCore

/// The router a test's measurements are told about. A test changes it between measurements or in the fake speed test.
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
    @Test(.enabled(if: NetworkUtilities.detectLocalRouter() != nil))
    func byDefaultItPingsTheRouterThisDeviceUses() async {
        let engine = await WiFiMeasurementEngine(
            wifiService: MockWiFiInfoService(), speedTestService: MockSpeedTestService(), pingService: pingService
        )

        _ = await engine.takeActiveMeasurement(at: 0.5, floorPlanY: 0.5)

        let pingedTheRouter = pingService.lastPingedHost == NetworkUtilities.detectLocalRouter()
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
        let speedTest = await MockSpeedTestService()
        await MainActor.run { speedTest.whileRunning = { router.address = "198.51.100.1" } }

        let point = await engine(router, speedTest: speedTest).takeActiveMeasurement(at: 0.5, floorPlanY: 0.5)

        #expect(pingService.pingCallCount == 0)
        #expect(point.latency == nil)
        #expect(point.downloadSpeed == 100)
        #expect(point.uploadSpeed == 50)
    }

    @Test func withNoKnownRouterItPingsNothingAndKeepsTheSpeeds() async {
        let point = await engine(FakeRouter(nil)).takeActiveMeasurement(at: 0.5, floorPlanY: 0.5)

        #expect(pingService.pingCallCount == 0)
        #expect(point.latency == nil)
        #expect(point.downloadSpeed == 100)
        #expect(point.uploadSpeed == 50)
    }

    private func engine(_ router: FakeRouter, speedTest: MockSpeedTestService? = nil) async -> WiFiMeasurementEngine {
        await WiFiMeasurementEngine(
            wifiService: MockWiFiInfoService(), speedTestService: speedTest ?? MockSpeedTestService(), pingService: pingService,
            routerAddress: { router.address }
        )
    }
}

/// The router an Active measurement may ping: the default route's, when it is on this device's own network (#968).
struct LocalRouterTests {
    private typealias Interface = NetworkUtilities.InterfaceAddress

    private static let lan = Interface(address: 0xC000_020A, netmask: 0xFFFF_FF00) // 192.0.2.10/24
    /// 198.51.100.6, linked to 198.51.100.5.
    private static let tunnel = Interface(address: 0xC633_6406, netmask: .max, peer: 0xC633_6405, isPointToPoint: true)
    /// 203.0.113.6/24, with the VPN's gateway inside it.
    private static let subnetTunnel = Interface(address: 0xCB00_7106, netmask: 0xFFFF_FF00, peer: 0xCB00_7106, isPointToPoint: true)

    private func router(_ router: String?, on networks: [Interface]) -> String? {
        NetworkUtilities.localRouter(router, on: .init(ipv4: networks))
    }

    @Test func theLANsRouterIsFoundWithAVPNUp() {
        #expect(router("192.0.2.1", on: [Self.subnetTunnel, Self.tunnel, Self.lan]) == "192.0.2.1")
    }

    @Test func theFarEndOfAVPNsLinkIsNotTheRouter() {
        #expect(router("198.51.100.5", on: [Self.lan, Self.tunnel]) == nil)
    }

    @Test func anAddressInsideAVPNsOwnNetworkIsNotTheRouter() {
        #expect(router("203.0.113.1", on: [Self.lan, Self.subnetTunnel]) == nil)
    }

    @Test func withNoDefaultRouteThereIsNoRouter() {
        #expect(router(nil, on: [Self.lan]) == nil)
    }
}
