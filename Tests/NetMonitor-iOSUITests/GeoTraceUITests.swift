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

        // The trace button turns into Stop while the trace runs, and located hops appear on the map.
        let stopButton = app.buttons.matching(
            NSPredicate(format: "identifier == 'geoTrace_button_trace' AND label == 'Stop'")
        ).firstMatch
        let hopAnnotation = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'geoTrace_label_annotation'")
        ).firstMatch
        XCTAssertTrue(
            waitForEither([stopButton, hopAnnotation], timeout: 15),
            "Tapping Trace should start the trace (Stop) or put a located hop on the map"
        )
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

        // Clear empties the hop list, so its own button and the map's hop annotations go away.
        XCTAssertTrue(waitForDisappearance(clearButton, timeout: 5), "Clear button should go once the hops are cleared")
        XCTAssertFalse(hopAnnotation.exists, "Hop annotations should be removed after clear")
    }

    // MARK: - Helpers

    private func openGeoTrace() {
        openTool(card: "tools_card_geo_trace", screen: "screen_geoTrace")
    }
}
