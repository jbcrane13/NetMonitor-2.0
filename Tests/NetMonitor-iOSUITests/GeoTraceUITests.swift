import XCTest

/// Geo Trace isn't offered while it has no location provider (#1083), and Traceroute still lists the
/// route with its times. `UITEST_GEOTRACE=1` gives a three-hop trace, so no trace is sent.
@MainActor
final class GeoTraceUITests: IOSUITestCase {
    /// Without these the dashboard would scan this network and look up its public address.
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_GEOTRACE": "1", "UITEST_FAKE_DEVICES": "1", "UITEST_FAKE_ISP": "1"] }

    func testToolsDoNotOfferGeoTrace() {
        // Its card stood between these two. The grid is lazy, so each is brought on screen first.
        for neighbour in ["tools_card_wake_on_lan", "tools_card_web_browser"] {
            revealToolCard(neighbour)
            XCTAssertFalse(toolCard("tools_card_geo_trace").exists, "Geo Trace should have no card near \(neighbour)")
            XCTAssertFalse(app.staticTexts["Geo Trace"].exists, "Nothing should be called Geo Trace near \(neighbour)")
        }
        captureScreenshot(named: "Tools_Actions_WithoutGeoTrace")
    }

    func testTracerouteListsHopsAndTimes() {
        openTool(card: "tools_card_traceroute", screen: "screen_tracerouteTool")
        clearAndTypeText("route.invalid", into: app.textFields["tracerouteTool_input_host"])
        app.buttons["tracerouteTool_button_run"].tap()
        requireExists(app.buttons["tracerouteTool_button_clear"], timeout: 10, message: "The trace should finish")

        let expected = [
            ("tracerouteTool_row_1", #"192\.0\.2\.1"#), ("tracerouteTool_row_1", #"2\.1 ms"#),
            ("tracerouteTool_row_2", #"198\.51\.100\.7"#), ("tracerouteTool_row_2", #"18\.4 ms"#),
            ("tracerouteTool_row_3", #"203\.0\.113\.9"#), ("tracerouteTool_row_3", #"31\.0 ms"#)
        ]
        for (row, text) in expected {
            XCTAssertTrue(app.text(carrying: row, matching: text).exists, "\(row) should show \(text)")
        }
        XCTAssertFalse(app.maps.firstMatch.exists, "Traceroute has no map")
        captureScreenshot(named: "Traceroute_HopsAndTimes")
    }
}
