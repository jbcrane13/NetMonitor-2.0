import XCTest

/// Geo Trace isn't offered while it has no location provider (#1083), and Traceroute still lists the
/// route with its times. The trace stays on this Mac.
@MainActor
final class GeoTraceUITests: MacOSUITestCase {
    /// Opens on Wi-Fi Heatmap: the dashboard asks for the public IP address and pings public hosts (#1153).
    override var additionalLaunchArguments: [String] { ["--seed-heatmap-survey", "--uitest-insight=unavailable"] }

    override func setUpWithError() throws {
        try super.setUpWithError()
        requireExists(ui("sidebar_nav_tools").firstMatch, timeout: 10, message: "The sidebar should appear")
        XCTAssertFalse(ui("contentView_nav_network").firstMatch.exists, "The dashboard should not open")
    }

    func testToolsDoNotOfferGeoTrace() {
        navigateToSidebar("tools")
        // The grid is lazy and Actions comes last, so in a short window its cards don't exist until it is scrolled to.
        let neighbour = ui("tools_card_wake_on_lan").firstMatch
        for _ in 0 ..< 5 where !(neighbour.waitForExistence(timeout: 2) && neighbour.isHittable) {
            ui("contentView_nav_tools").firstMatch.scroll(byDeltaX: 0, deltaY: -400)
        }
        XCTAssertTrue(neighbour.exists && neighbour.isHittable, "Wake on LAN, its neighbour, should be on screen")
        XCTAssertFalse(ui("tools_card_geo_trace").firstMatch.exists, "Geo Trace should have no card")
        XCTAssertFalse(app.staticTexts["Geo Trace"].exists, "Nothing should be called Geo Trace")
        captureScreenshot(named: "Tools_WithoutGeoTrace", croppedTo: elements([
            "tools_section_monitoring", "tools_card_speed_test", "tools_card_wifi_heatmap", "tools_section_actions", "tools_card_wake_on_lan"
        ]))
    }

    func testTracingThisMacListsOneHopWithItsTime() {
        openTool(cardID: "tools_card_traceroute", sheetElement: "traceroute_textfield_host")
        let host = app.textFields["traceroute_textfield_host"]
        clearAndTypeText("127.0.0.1", into: host)
        XCTAssertEqual(host.value as? String, "127.0.0.1", "The trace must not go to a host saved earlier")
        app.buttons["traceroute_button_run"].click()

        requireExists(app.buttons["traceroute_button_clear"], timeout: 30, message: "The trace should finish")
        requireExists(app.staticTexts["127.0.0.1"].firstMatch, message: "The hop should show its address")
        let time = app.staticTexts.matching(NSPredicate(format: "value MATCHES %@ OR label MATCHES %@", #".*\d ms.*"#, #".*\d ms.*"#)).firstMatch
        requireExists(time, message: "The hop should show its time")
        XCTAssertFalse(ui("traceroute_row_2").firstMatch.exists, "A route to this Mac has no second hop")
        captureScreenshot(named: "Traceroute_ThisMac", croppedTo: elements([
            "traceroute_textfield_host", "traceroute_button_run", "traceroute_section_hops", "traceroute_button_clear"
        ]))
    }

    /// The tool pane's elements that show in a picture, as in `scripts/ax/1083-geo-trace-hidden.sh`.
    private func elements(_ ids: [String]) -> [XCUIElement] {
        ids.map { ui($0).firstMatch }
    }
}
