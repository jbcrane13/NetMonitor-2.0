import XCTest

/// Geo Trace isn't offered while it has no location provider (#1083), and Traceroute still lists the
/// route with its times. `UITEST_GEOTRACE=1` gives a three-hop trace, so no trace is sent.
@MainActor
final class GeoTraceUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_GEOTRACE": "1"] }

    func testToolsDoNotOfferGeoTrace() {
        // Its card stood between these two. The grid is lazy, so each is brought on screen first.
        for neighbour in ["tools_card_wake_on_lan", "tools_card_web_browser"] {
            revealToolCard(neighbour)
            XCTAssertFalse(toolCard("tools_card_geo_trace").exists, "Geo Trace should have no card near \(neighbour)")
            XCTAssertFalse(app.staticTexts["Geo Trace"].exists, "Nothing should be called Geo Trace near \(neighbour)")
        }
        captureScreenshot(named: "Tools_Actions_WithoutGeoTrace")
    }

    func testTracerouteListsHopsTimesAndASilentHop() {
        openTool(card: "tools_card_traceroute", screen: "screen_tracerouteTool")
        // Return starts the trace and closes the keyboard, which could cover the last hop.
        clearAndTypeText("silent.invalid\n", into: app.textFields["tracerouteTool_input_host"])
        requireExists(app.buttons["tracerouteTool_button_clear"], timeout: 10, message: "The trace should finish")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "The keyboard should close")

        let expected = [
            ("tracerouteTool_row_1", #"192\.0\.2\.1"#), ("tracerouteTool_row_1", #"2\.1 ms"#),
            ("tracerouteTool_row_2", #"\*"#),
            ("tracerouteTool_row_3", #"203\.0\.113\.9"#), ("tracerouteTool_row_3", #"31\.0 ms"#)
        ]
        revealWhole(
            app.text(carrying: "tracerouteTool_row_3", matching: #"31\.0 ms"#), named: "The last hop",
            in: app.scrollViews.firstMatch, marker: app.buttons.matching(identifier: "tracerouteTool_button_run")
        )
        let top = app.navigationBars.firstMatch.frame.maxY
        let tabBar = app.tabBars.firstMatch // An iPad has a sidebar instead.
        let bottom = tabBar.exists ? tabBar.frame.minY : app.frame.maxY
        for (row, text) in expected {
            let label = app.text(carrying: row, matching: text)
            XCTAssertTrue(label.exists, "\(row) should show \(text)")
            XCTAssertTrue(
                label.frame.minY >= top && label.frame.maxY <= bottom && label.isHittable,
                "\(text) in \(row) should be on screen, at \(label.frame)"
            )
        }
        XCTAssertFalse(app.maps.firstMatch.exists, "Traceroute has no map")
        captureScreenshot(named: "Traceroute_HopsTimesAndSilentHop")
    }

    /// The user lowers Max Hops, and the trace ends at a router: the page says why (#1170). The pictures show which badge is green.
    func testMaxHopsEndsATraceBeforeItsTarget() {
        openTool(card: "tools_card_traceroute", screen: "screen_tracerouteTool")
        app.byID("tracerouteTool_picker_maxHops").tap()
        requireExists(app.buttons["15"], message: "Max Hops should offer 15").tap()
        let field = app.textFields["tracerouteTool_input_host"]
        clearAndTypeText("limit.invalid\n", into: field)
        let line = app.staticTexts["Stopped at Max Hops (15) before the target answered."]
        requireExists(line, timeout: 10, message: "The page should say that Max Hops ended the trace")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "The keyboard should close")
        revealWhole(line, named: "The line", in: app.scrollViews.firstMatch, marker: app.buttons.matching(identifier: "tracerouteTool_button_run"))
        let router = app.text(carrying: "tracerouteTool_row_15", matching: #"192\.0\.2\.15"#)
        XCTAssertTrue(router.isHittable && router.frame.maxY < line.frame.minY, "The last router should be on screen above the line")
        XCTAssertFalse(app.byID("tracerouteTool_row_16").exists)
        captureScreenshot(named: "Traceroute_MaxHops_Router")

        clearAndTypeText("target.invalid\n", into: field)
        requireExists(app.text(carrying: "tracerouteTool_row_3", matching: #"203\.0\.113\.9"#), timeout: 10, message: "The target should answer")
        XCTAssertFalse(line.exists)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "The keyboard should close")
        captureScreenshot(named: "Traceroute_MaxHops_Target")
    }
}
