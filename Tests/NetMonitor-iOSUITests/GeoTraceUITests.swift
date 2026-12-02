import XCTest

@MainActor
final class GeoTraceUITests: IOSUITestCase {

    func testGeoTraceScreenOpensFromToolsGrid() {
        openGeoTrace()
        requireExists(
            app.byID("screen_geoTrace"),
            timeout: 8,
            message: "Geo Trace screen should open from tools grid"
        )
    }

    func testGeoTraceHasInputAndTraceButton() {
        openGeoTrace()

        requireExists(
            app.textFields["geoTrace_input_host"],
            message: "Host input field should be visible"
        )

        requireExists(
            app.buttons["geoTrace_button_trace"],
            message: "Trace button should be visible"
        )
    }

    func testGeoTraceMapIsVisible() {
        openGeoTrace()

        requireExists(
            app.descendants(matching: .any)["geoTrace_label_map"],
            timeout: 8,
            message: "Map view should be visible"
        )
    }

    func testGeoTraceButtonDisabledWithEmptyHost() {
        openGeoTrace()

        // Trace button should be disabled when host is empty
        let traceButton = app.buttons["geoTrace_button_trace"]
        requireExists(traceButton, message: "Trace button should exist")
        XCTAssertFalse(traceButton.isEnabled, "Trace button should be disabled with empty host")
    }

    func testGeoTraceButtonEnabledAfterHostEntry() {
        openGeoTrace()

        clearAndTypeText("8.8.8.8", into: app.textFields["geoTrace_input_host"])

        let traceButton = app.buttons["geoTrace_button_trace"]
        XCTAssertTrue(traceButton.isEnabled, "Trace button should be enabled with a host")
    }

    func testGeoTraceTriggersTraceAndShowsOutcome() {
        openGeoTrace()
        clearAndTypeText("8.8.8.8", into: app.textFields["geoTrace_input_host"])
        app.buttons["geoTrace_button_trace"].tap()

        // After tap, verify either:
        // - Stop button appears (trace is running)
        // - Hop annotations appear on map
        // - Error message appears (network unavailable on simulator)
        // - Results section appears
        let stopButton = app.buttons.matching(
            NSPredicate(format: "identifier == 'geoTrace_button_trace' AND label == 'Stop'")
        ).firstMatch
        let hopAnnotation = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'geoTrace_label_annotation'")
        ).firstMatch
        let errorLabel = app.descendants(matching: .any)["geoTrace_error"]
        let resultsSection = app.descendants(matching: .any)["geoTrace_results"]
        let anyOutcome = app.staticTexts.matching(NSPredicate(format:
            "label CONTAINS[c] 'hop' OR label CONTAINS[c] 'error' OR label CONTAINS[c] 'unreachable' OR label CONTAINS[c] 'timeout'"
        )).firstMatch

        let deadline = Date().addingTimeInterval(15)
        var outcomeFound = false
        while Date() < deadline {
            if stopButton.exists || hopAnnotation.exists || errorLabel.exists ||
               resultsSection.exists || anyOutcome.exists {
                outcomeFound = true
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }

        XCTAssertTrue(outcomeFound, "Geo trace should produce a visible outcome after tapping Trace")
    }

    func testGeoTraceClearRemovesResults() {
        openGeoTrace()
        clearAndTypeText("1.1.1.1", into: app.textFields["geoTrace_input_host"])
        app.buttons["geoTrace_button_trace"].tap()

        // A full trace can take minutes (30 hops, 3 probes each), and Clear shows only once it has
        // stopped with hops, so wait for a located hop and then stop the trace.
        let hopAnnotation = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'geoTrace_label_annotation'")
        ).firstMatch
        requireExists(hopAnnotation, timeout: 45, message: "A located hop should appear on the map")
        let stopButton = app.buttons.matching(
            NSPredicate(format: "identifier == 'geoTrace_button_trace' AND label == 'Stop'")
        ).firstMatch
        if stopButton.exists {
            stopButton.tap()
        }

        // The results' Clear button, not the host field's clear button (both match "clear").
        let clearButton = app.buttons["geoTrace_button_clear"]
        requireExists(clearButton, timeout: 10, message: "Clear button should appear once the trace has stopped with hops").tap()

        // After clear, results/hops should be gone and input should be empty or reset
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))

        let resultsSection = app.descendants(matching: .any)["geoTrace_results"]

        XCTAssertFalse(resultsSection.exists, "Results should be removed after clear")
        XCTAssertFalse(hopAnnotation.exists, "Hop annotations should be removed after clear")
    }

    // MARK: - Helpers

    private func openGeoTrace() {
        openTool(card: "tools_card_geo_trace", screen: "screen_geoTrace")
    }
}
