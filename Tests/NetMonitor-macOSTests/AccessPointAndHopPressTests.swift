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

    @Test func pressingANearbyAccessPointDrawsTheMapFromItsMeasurements() async throws {
        let model = try surveyedModel()
        try await withPage(WiFiHeatmapView(pendingSurveyURL: .constant(nil), viewModel: model)) { hosted in
            try await openNearbyAPs(in: hosted)
            try await HostedWindow.waitUntil("the full map is drawn") { picture(hosted.canvas?.heatmapCGImage) == rendered(model, from: nil) }

            press(hosted.element("heatmapSidebar_row_02:00:00:00:00:82"))

            try await HostedWindow.waitUntil("the map is the second access point's") {
                picture(hosted.canvas?.heatmapCGImage) == rendered(model, from: "02:00:00:00:00:82")
            }
            try save(hosted, as: "983-second-ap")
        }
    }

    @Test func anAccessPointWithoutMeasurementsClearsTheMapUntilAllAPsIsChosen() async throws {
        let model = try surveyedModel()
        try await withPage(WiFiHeatmapView(pendingSurveyURL: .constant(nil), viewModel: model)) { hosted in
            try await openNearbyAPs(in: hosted)

            try await HostedWindow.waitUntil("the full map is drawn") {
                picture(hosted.canvas?.heatmapCGImage) == rendered(model, from: nil)
            }

            press(hosted.element("heatmapSidebar_row_02:00:00:00:00:83"))

            try await HostedWindow.waitUntil("the map clears") { hosted.canvas != nil && hosted.canvas?.heatmapCGImage == nil }
            #expect(!model.isHeatmapGenerated)
            try save(hosted, as: "983-no-measurements")
            try await HostedWindow.waitUntil("the AP Filter shows") { hosted.element("heatmap_picker_apFilter") != nil }
            try await choose("All APs", from: hosted.element("heatmap_picker_apFilter"))

            try await HostedWindow.waitUntil("the full map is back") {
                picture(hosted.canvas?.heatmapCGImage) == rendered(model, from: nil)
            }
            #expect(model.selectedAPFilter == nil)
            try save(hosted, as: "983-all-aps-again")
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

    // MARK: - A survey of two access points, its map drawn, on the Survey tab

    private func surveyedModel() throws -> WiFiHeatmapViewModel {
        var survey = SurveyFixture.inProgress
        survey.measurementPoints = [(0.2, 0.3, -40, "81"), (0.3, 0.6, -55, "81"), (0.7, 0.4, -70, "82"), (0.8, 0.7, -85, "82")]
            .map { x, y, rssi, suffix in
                MeasurementPoint(floorPlanX: x, floorPlanY: y, rssi: rssi, ssid: "AP \(suffix)", bssid: "02:00:00:00:00:\(suffix)")
            }
        let model = WiFiHeatmapViewModel(
            heatmapService: MockTwoAccessPoints(), insightService: UnavailableInsightService(), seededSurvey: survey
        )
        model.sidebarMode = .survey
        return model
    }

    private func openNearbyAPs(in hosted: HostedWindow) async throws {
        try await HostedWindow.waitUntil("the sidebar shows") { disclosureTriangle(in: hosted) != nil }
        press(disclosureTriangle(in: hosted))
        try await HostedWindow.waitUntil("the section opens") { hosted.element("heatmap_button_scanAPs") != nil }
        press(hosted.element("heatmap_button_scanAPs"))
        try await HostedWindow.waitUntil("the access points show") { hosted.element("heatmapSidebar_row_02:00:00:00:00:83") != nil }
    }

    /// The map drawn from one access point's measurements, or from all of them.
    private func rendered(_ model: WiFiHeatmapViewModel, from bssid: String?) -> Data? {
        picture(HeatmapRenderer(configuration: .init(opacity: model.overlayOpacity)).render(
            points: model.measurementPoints.filter { bssid == nil || $0.bssid == bssid },
            visualization: model.selectedVisualization, colorScheme: model.colorScheme
        ))
    }

    /// The page's own window as a PNG in the test's temporary directory, to look at.
    private func save(_ hosted: HostedWindow, as name: String) throws {
        let view = try #require(hosted.window.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(name).png")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: url)
        print("PICTURE \(url.path())")
    }

    private func picture(_ image: CGImage?) -> Data? {
        image?.dataProvider?.data as Data?
    }

    /// Opens the pop-up as a press does, takes `title` from its menu and closes it.
    private func choose(_ title: String, from popUp: NSObject?) async throws {
        let chosen = Chosen()
        let observer = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil
        ) { note in
            nonisolated(unsafe) let opened = note.object as? NSMenu
            MainActor.assumeIsolated {
                guard let menu = opened else { return }
                nonisolated(unsafe) let tracked = menu
                // Tracking starts after this notice, so a cancel made now is lost: do it from inside the tracking loop.
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated {
                        let index = tracked.indexOfItem(withTitle: title)
                        if index >= 0 {
                            tracked.performActionForItem(at: index)
                            chosen.done = true
                        }
                        tracked.cancelTracking()
                    }
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        // From the run loop: an open menu holds whatever opened it until it closes.
        nonisolated(unsafe) let target = popUp
        RunLoop.main.perform { MainActor.assumeIsolated { press(target) } }
        try await HostedWindow.waitUntil("the menu offers it") { chosen.done }
        // A menu left tracking holds the run loop from every later test: a default-mode block shows it is free.
        RunLoop.main.perform { MainActor.assumeIsolated { chosen.closed = true } }
        try await HostedWindow.waitUntil("the menu has closed") { chosen.closed }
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

@MainActor
private final class Chosen {
    var done = false
    var closed = false
}

private final class MockTwoAccessPoints: MacWiFiSignalProviding {
    @MainActor func currentSignal() -> SignalSnapshot? { nil }

    func scanForNearbyAPs() async -> [NearbyAP] {
        // The third has no measurements in any survey here.
        let found = [("First AP", "02:00:00:00:00:81", 1), ("Second AP", "02:00:00:00:00:82", 6), ("Third AP", "02:00:00:00:00:83", 11)]
        return found.map { name, bssid, channel in
            NearbyAP(id: bssid, ssid: name, bssid: bssid, rssi: -50, channel: channel, band: nil, noise: nil)
        }
    }
}
