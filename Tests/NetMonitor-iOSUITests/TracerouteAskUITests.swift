import XCTest

/// Traceroute asks before another server is told what you trace (#811, #750, #752). `UITEST_GEOTRACE=1`
/// stands in for this device's trace and for the server, so nothing is sent.
@MainActor
final class TracerouteAskUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_GEOTRACE": "1"] }

    /// Return starts the trace and closes the keyboard.
    private func trace(_ host: String) {
        clearAndTypeText(host + "\n", into: app.textFields["tracerouteTool_input_host"])
        let expected = "This device couldn't trace the route.\n\(host) is reachable. It answered in 12 ms."
        requireExists(app.staticTexts[expected], timeout: 10, message: "The page should say the route is unknown")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "The keyboard should close")
        XCTAssertFalse(app.byID("tracerouteTool_section_hops").exists, "No row should be made up")
    }

    func testAnotherServerIsAskedOnlyAfterTheTap() {
        openTool(card: "tools_card_traceroute", screen: "screen_tracerouteTool")
        let ask = app.buttons["tracerouteTool_button_askRemote"]
        trace("noroute-local.invalid")
        XCTAssertFalse(ask.exists, "A local address has no button")
        captureScreenshot(named: "Traceroute_NoRoute_Local")

        let host = "noroute-203-0-113-9.us-west.compute.example.invalid"
        trace(host)
        XCTAssertTrue(ask.isHittable, "The button should be on screen")
        let offer = app.staticTexts["tracerouteTool_text_offer"]
        XCTAssertLessThan(offer.frame.maxY, ask.frame.minY, "What is sent, and to whom, comes before the button")
        XCTAssertEqual(ask.label, "Trace from another server. \(offer.label)")
        captureScreenshot(named: "Traceroute_NoRoute_Offer")
        // The offer and the request are about the traced host, whatever is typed next.
        app.buttons["tracerouteTool_input_host_button_clear"].tap()
        clearAndTypeText("other.invalid", into: app.textFields["tracerouteTool_input_host"])
        XCTAssertTrue(offer.label.hasSuffix(": \(host)"))
        ask.tap()

        let origin = app.staticTexts["Traced by check-host.net from Vienna, Austria, not from this device."]
        requireExists(origin, timeout: 10, message: "The page should say who traced")
        XCTAssertTrue(app.staticTexts["Route to \(host)"].exists, "The page should say whose route it is")
        // The stand-in's last row is the host it was asked about, and its time how often it was asked.
        for (row, text) in [("1", #"198\.51\.100\.7"#), ("2", NSRegularExpression.escapedPattern(for: host)), ("2", #"1\.0 ms"#)] {
            let label = app.text(carrying: "tracerouteTool_row_\(row)", matching: text)
            XCTAssertTrue(label.exists && label.frame.minY > origin.frame.maxY, "Row \(row) should show \(text) below who traced")
        }
        XCTAssertFalse(ask.exists)
        captureScreenshot(named: "Traceroute_FromAnotherServer")
    }
}
