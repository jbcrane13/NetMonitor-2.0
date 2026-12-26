import XCTest

// Stop a trace, then start another (#751). `UITEST_GEOTRACE=1` gives a three-hop trace; for a
// host starting "hold" it stays running until it is stopped.

@MainActor
final class TraceStopRestartUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_GEOTRACE": "1"] }

    /// Traces a held host, stops it, then traces another and waits for that one to finish.
    private func stopThenRestart(field: String, button: String, clear: String, screenshot: String) {
        let host = app.textFields[field]
        clearAndTypeText("hold.example\n", into: host)
        let run = app.buttons[button]
        // Return may have started the trace already.
        if run.label.contains("Stop") == false, app.buttons[clear].exists == false {
            run.tap()
        }
        XCTAssertTrue(wait(for: run, label: "Stop"), "The held trace should still be running")
        run.tap()
        XCTAssertFalse(wait(for: run, label: "Stop", timeout: 1), "Stopping should end the running state")

        clearAndTypeText("second.example\n", into: host)
        if app.buttons[clear].waitForExistence(timeout: 2) == false {
            run.tap()
        }
        requireExists(app.buttons[clear], timeout: 10, message: "The second trace should finish with its results")
        XCTAssertFalse(run.label.contains("Stop"), "Nothing should still be running")
        captureScreenshot(named: screenshot)
    }

    private func wait(for button: XCUIElement, label: String, timeout: TimeInterval = 5) -> Bool {
        let carries = NSPredicate(format: "label CONTAINS %@", label)
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: carries, object: button)], timeout: timeout) == .completed
    }

    func testTracerouteStopThenRestartShowsTheNewTrace() {
        openTool(card: "tools_card_traceroute", screen: "screen_tracerouteTool")
        stopThenRestart(
            field: "tracerouteTool_input_host", button: "tracerouteTool_button_run",
            clear: "tracerouteTool_button_clear", screenshot: "Traceroute_StopThenRestart"
        )
        XCTAssertTrue(app.byID("tracerouteTool_row_3").exists, "The second trace's three hops should be listed")
        XCTAssertFalse(app.byID("tracerouteTool_row_4").exists, "No hop from the stopped trace should be added")
    }

    func testGeoTraceStopThenRestartShowsTheNewTrace() {
        openTool(card: "tools_card_geo_trace", screen: "screen_geoTrace")
        stopThenRestart(
            field: "geoTrace_input_host", button: "geoTrace_button_trace",
            clear: "geoTrace_button_clear", screenshot: "GeoTrace_StopThenRestart"
        )
    }
}
