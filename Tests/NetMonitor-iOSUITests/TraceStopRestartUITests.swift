import XCTest

// Stop a trace, then start another (#751). `UITEST_GEOTRACE=1` gives a three-hop trace; for a
// host starting "hold" it stays running until it is stopped.

@MainActor
final class TraceStopRestartUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_GEOTRACE": "1"] }

    /// Traces a held host, stops it, then traces another and waits for that one to finish.
    /// No Return keys: each trace starts from the button.
    private func stopThenRestart(field: String, button: String, clear: String, heldHop: XCUIElement? = nil) {
        let host = app.textFields[field]
        clearAndTypeText("hold.example", into: host)
        let run = app.buttons[button]
        run.tap()
        XCTAssertTrue(wait(for: run, label: "Stop"), "The held trace should still be running")
        if let heldHop {
            requireExists(heldHop, message: "The held trace's hop should be on screen")
        }
        run.tap()
        XCTAssertFalse(wait(for: run, label: "Stop", timeout: 1), "Stopping should end the running state")

        clearAndTypeText("second.example", into: host)
        run.tap()
        requireExists(app.buttons[clear], timeout: 10, message: "The second trace should finish with its results")
        XCTAssertFalse(run.label.contains("Stop"), "Nothing should still be running")
    }

    private func wait(for button: XCUIElement, label: String, timeout: TimeInterval = 5) -> Bool {
        let carries = NSPredicate(format: "label CONTAINS %@", label)
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: carries, object: button)], timeout: timeout) == .completed
    }

    func testTracerouteStopThenRestartShowsTheNewTrace() {
        openTool(card: "tools_card_traceroute", screen: "screen_tracerouteTool")
        // Only the held trace has this hop, and only the second one has 203.0.113.9.
        let held = app.staticTexts["192.0.2.66"]
        stopThenRestart(
            field: "tracerouteTool_input_host", button: "tracerouteTool_button_run",
            clear: "tracerouteTool_button_clear", heldHop: held
        )
        requireExists(app.staticTexts["203.0.113.9"], message: "The second trace's last hop should be listed")
        XCTAssertFalse(held.exists, "The stopped trace's hop should be gone")
        captureScreenshot(named: "Traceroute_StopThenRestart")
    }

    func testGeoTraceStopThenRestartShowsTheNewTrace() {
        openTool(card: "tools_card_geo_trace", screen: "screen_geoTrace")
        stopThenRestart(field: "geoTrace_input_host", button: "geoTrace_button_trace", clear: "geoTrace_button_clear")
        // Only the second trace's hops have places, so a marker on the map is its own.
        let placed = NSPredicate(
            format: "identifier BEGINSWITH 'geoTrace_label_annotation' OR (identifier == 'VKPointFeature' AND label == 'Map pin')"
        )
        let marker = app.descendants(matching: .any).matching(placed).firstMatch
        requireExists(marker, timeout: 30, message: "A place of the second trace should be on the map")
        captureScreenshot(named: "GeoTrace_StopThenRestart")
    }
}
