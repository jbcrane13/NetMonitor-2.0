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
            let messageID = "heatmap_text_noAPMeasurements"
            try await HostedWindow.waitUntil("the message is hidden for an access point with measurements") {
                hosted.element(messageID) == nil
            }
            #expect(hosted.element(messageID) == nil)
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
            let pickerID = "heatmap_picker_apFilter"
            let messageID = "heatmap_text_noAPMeasurements"
            @MainActor func selectedAPName() -> String? {
                guard let picker = hosted.element(pickerID) else { return nil }
                return (picker as? NSPopUpButton)?.titleOfSelectedItem ?? (read("accessibilityValue", of: picker) as? String)
            }
            try await HostedWindow.waitUntil("the AP Filter shows") { hosted.isInView(pickerID) }
            try await HostedWindow.waitUntil("Third AP is selected") { selectedAPName() == "Third AP" }
            try await HostedWindow.waitUntil("the no-measurements message is visible") {
                hosted.text(messageID) == "No measurements for this access point." && hosted.isInView(messageID)
            }
            try save(hosted, as: "998-no-measurements")
            // The picker draws its own pop-up, which only a menu on screen can choose from: set what its binding sets.
            // The redraw is still the picker's own onChange, on screen since the sidebar went to Analyze.
            model.selectedAPFilter = nil

            try await HostedWindow.waitUntil("the full map returns") {
                picture(hosted.canvas?.heatmapCGImage) == rendered(model, from: nil)
            }
            try await HostedWindow.waitUntil("All APs is selected") { selectedAPName() == "All APs" }
            try await HostedWindow.waitUntil("the no-measurements message is gone") { hosted.element(messageID) == nil }
            #expect(model.selectedAPFilter == nil)
            try save(hosted, as: "998-all-aps-again")
        }
    }

    /// A render already running ends after the press: it can't bring the map back (#999).
    @Test func aRunningRenderDoesNotBringBackTheMapAPressCleared() async throws {
        let model = try surveyedModel()
        try await withPage(WiFiHeatmapView(pendingSurveyURL: .constant(nil), viewModel: model)) { hosted in
            try await openNearbyAPs(in: hosted)
            try await HostedWindow.waitUntil("the full map is drawn") { picture(hosted.canvas?.heatmapCGImage) == rendered(model, from: nil) }

            model.generateHeatmap()
            let render = try #require(model.renderTask)
            press(hosted.element("heatmapSidebar_row_02:00:00:00:00:83"))
            // No `await` since the render began, so it hasn't landed.
            #expect(!model.isHeatmapGenerated, "the press has cleared the map")
            await render.value

            // The canvas takes the threshold and the map in one update, so once it has the one it has the other.
            model.isCoverageThresholdEnabled = true
            try await HostedWindow.waitUntil("the page has updated") { hosted.canvas?.coverageThreshold != nil }
            #expect(hosted.canvas?.heatmapCGImage == nil)
            try save(hosted, as: "999-stays-cleared")
        }
    }

    /// The first map after Start Survey is still being drawn when Undo takes the last point away (#1028).
    @Test func pressingUndoDuringTheFirstDrawKeepsThePointOutOfTheMap() async throws {
        let model = try surveyedModel()
        try await withPage(WiFiHeatmapView(pendingSurveyURL: .constant(nil), viewModel: model)) { hosted in
            try await HostedWindow.waitUntil("the full map is drawn") { picture(hosted.canvas?.heatmapCGImage) == rendered(model, from: nil) }
            model.startSurvey()
            let four = try #require(rendered(model, from: nil))
            model.state.recordMeasurement(MeasurementPoint(floorPlanX: 0.5, floorPlanY: 0.9, rssi: -85, bssid: "02:00:00:00:00:82"))
            let five = try #require(rendered(model, from: nil))
            #expect(four != five)
            try await HostedWindow.waitUntil("the map is cleared and Undo can be pressed") {
                hosted.canvas != nil && hosted.canvas?.heatmapCGImage == nil
                    && hosted.element("heatmap_button_undo")?.value(forKey: "accessibilityEnabled") as? Bool == true
            }

            model.stopSurvey()
            let firstDraw = try #require(model.renderTask)
            press(hosted.element("heatmap_button_undo"))
            // No `await` since the draw began, so it hasn't landed.
            try #require(model.measurementPoints.count == 4, "the press took the point away")
            #expect(!model.isHeatmapGenerated)
            await firstDraw.value

            try await HostedWindow.waitUntil("the page shows the map of the four points left") { picture(hosted.canvas?.heatmapCGImage) == four }
            try save(hosted, as: "1028-undone-point")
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
        // The third has no measurements in any survey here.
        let found = [("First AP", "02:00:00:00:00:81", 1), ("Second AP", "02:00:00:00:00:82", 6), ("Third AP", "02:00:00:00:00:83", 11)]
        return found.map { name, bssid, channel in
            NearbyAP(id: bssid, ssid: name, bssid: bssid, rssi: -50, channel: channel, band: nil, noise: nil)
        }
    }
}
