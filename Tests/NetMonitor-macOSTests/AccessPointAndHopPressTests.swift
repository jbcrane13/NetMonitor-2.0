import AppKit
import NetMonitorCore
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// A nearby access point and a hop on the Geo Trace map open when an assistive client presses them (#959).
@Suite("Access point and hop press (#959)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct AccessPointAndHopPressTests {
    @Test func pressingTheSecondNearbyAccessPointShowsItInAnalyze() async throws {
        let second = "02:00:00:00:00:82"
        let row = "heatmapSidebar_row_\(second)"
        let model = WiFiHeatmapViewModel(heatmapService: MockTwoAccessPoints(), insightService: UnavailableInsightService(), seededSurvey: nil)
        try await withPage(HeatmapSidebarView(viewModel: model)) { hosted in
            try await HostedWindow.waitUntil("the sidebar shows") { disclosureTriangle(in: hosted) != nil }
            press(disclosureTriangle(in: hosted))
            try await HostedWindow.waitUntil("the section opens") { hosted.element("heatmap_button_scanAPs") != nil }
            press(hosted.element("heatmap_button_scanAPs"))
            try await HostedWindow.waitUntil("both access points show") {
                hosted.element("heatmapSidebar_row_02:00:00:00:00:81") != nil && hosted.element(row) != nil
            }

            press(hosted.element(row))

            try await HostedWindow.waitUntil("Analyze opens") { hosted.element("heatmap_picker_apFilter") != nil }
            #expect(model.selectedAPFilter == second)
        }
    }

    /// A page with Apple's map asks Apple for tiles, so this isn't in the default run (#985).
    @Test(.liveNetwork) func pressingTheSecondHopShowsItsDetails() async throws {
        let hops = [hop(1, latitude: 40, longitude: -100), hop(2, latitude: 48, longitude: 5)]
        try await withPage(GeoTraceView(hops: hops)) { hosted in
            try await HostedWindow.waitUntil("both hops show") {
                hosted.element("geoTrace_label_hopAnnotation1") != nil && hosted.element("geoTrace_label_hopAnnotation2") != nil
            }

            press(hosted.element("geoTrace_label_hopAnnotation2"))

            try await HostedWindow.waitUntil("a hop's details show") { hosted.element("geoTrace_button_popupClose") != nil }
            #expect(texts(in: hosted).contains("City 2, Testland"))
            #expect(!texts(in: hosted).contains("City 1, Testland"))
        }
    }

    // MARK: - Pages

    private func withPage(_ page: some View, _ body: (HostedWindow) async throws -> Void) async throws {
        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let hosted = HostedWindow()
        defer { hosted.close() }
        hosted.show(page)
        try await body(hosted)
    }

    private func hop(_ number: Int, latitude: Double, longitude: Double) -> GeoTraceHop {
        let address = "192.0.2.\(number)"
        var hop = GeoTraceHop(hop: TracerouteHop(hopNumber: number, ipAddress: address, times: [12]))
        hop.location = GeoLocation(
            ip: address, country: "Testland", countryCode: "TL", region: "", city: "City \(number)",
            latitude: latitude, longitude: longitude, isp: nil
        )
        return hop
    }

    // MARK: - What an assistive client finds and does

    private func press(_ element: NSObject?) {
        _ = element?.perform(NSSelectorFromString("accessibilityPerformPress"))
    }

    /// The only one in the sidebar. Its own identifier is empty.
    private func disclosureTriangle(in hosted: HostedWindow) -> NSObject? {
        elements(in: hosted).first { read("accessibilityRole", of: $0) as? String == NSAccessibility.Role.disclosureTriangle.rawValue }
    }

    private func texts(in hosted: HostedWindow) -> [String] {
        elements(in: hosted).compactMap { read("accessibilityValue", of: $0) as? String }
    }

    private func elements(in hosted: HostedWindow) -> [NSObject] {
        var queue: [Any] = [hosted.window]
        var visited = Set<ObjectIdentifier>()
        var found: [NSObject] = []
        while let next = queue.popLast() {
            guard let object = next as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { continue }
            found.append(object)
            queue += read("accessibilityChildren", of: object) as? [Any] ?? []
            queue += (object as? NSView)?.subviews ?? []
        }
        return found
    }

    private func read(_ name: String, of object: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }
}

private final class MockTwoAccessPoints: MacWiFiSignalProviding {
    @MainActor func currentSignal() -> SignalSnapshot? { nil }

    func scanForNearbyAPs() async -> [NearbyAP] {
        [("First AP", "02:00:00:00:00:81", 1), ("Second AP", "02:00:00:00:00:82", 6)].map { name, bssid, channel in
            NearbyAP(id: bssid, ssid: name, bssid: bssid, rssi: -50, channel: channel, band: nil, noise: nil)
        }
    }
}
