import XCTest

// "Explain this result" on Geo Trace (#723). `UITEST_GEOTRACE=1` gives a three-hop trace whose
// places arrive 4 s after the trace ends, as the real lookups do, and a model that answers at
// once with four sentences. The screen, its view model and the explanation card are the app's own.

/// The same text as `UITestGeoTrace.answer` in the app (this target can't import it): change both.
private let explanation = "The trace reached the destination in three hops, so the path from this network is working. "
    + "The first hop is your own router, and it answered quickly. "
    + "The middle hop belongs to a carrier along the way, and its delay is normal for that distance. "
    + "Nothing on this path points to a problem with your connection."

private extension IOSUITestCase {
    /// Traces example.com and taps "Explain this result"; returns the explanation's text element.
    func traceAndExplain() -> XCUIElement {
        openTool(card: "tools_card_geo_trace", screen: "screen_geoTrace")
        // Return starts the trace and puts the keyboard away, so the card below isn't covered.
        clearAndTypeText("example.com\n", into: app.textFields["geoTrace_input_host"])
        XCTAssertTrue(waitForDisappearance(app.keyboards.firstMatch, timeout: 5), "The keyboard should go once the trace starts")

        let explain = app.byID("geoTrace_insight_button_explain")
        requireExists(explain, timeout: 15, message: "Explain this result should be offered for the finished trace").tap()
        let text = app.byID("geoTrace_insight_label_text")
        requireExists(text, timeout: 5, message: "The explanation should appear")
        return text
    }

    /// Waits until a hop's place is on the map: the lookups, which all answer 4 s after the
    /// trace ends, have landed, so anything they do to the explanation has happened. Only hops
    /// inside the map's visible region are in the accessibility tree, as the app's marker or
    /// as MapKit's own "Map pin" for it, so this waits for the first one of either.
    func waitForThePlacesOnTheMap() {
        let placed = NSPredicate(
            format: "identifier BEGINSWITH 'geoTrace_label_annotation' OR (identifier == 'VKPointFeature' AND label == 'Map pin')"
        )
        let marker = app.descendants(matching: .any).matching(placed).firstMatch
        requireExists(marker, timeout: 30, message: "A hop's place should be on the map")
    }
}

@MainActor
final class GeoTraceExplanationUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_GEOTRACE": "1"] }

    func testExplanationStaysWholeAfterThePlacesArrive() {
        let text = traceAndExplain()
        waitForThePlacesOnTheMap()

        XCTAssertTrue(text.exists, "The explanation should still be on screen after the places arrived")
        XCTAssertFalse(app.byID("geoTrace_insight_button_explain").exists, "The card should not go back to Explain this result")
        XCTAssertEqual(text.label, explanation)

        // Its whole height is on screen: it ends above the tab bar, and the note under it is in view.
        let note = app.byID("geoTrace_insight_label_generated")
        XCTAssertTrue(note.isHittable, "The note under the explanation should be in view")
        XCTAssertLessThanOrEqual(text.frame.maxY, app.tabBars.firstMatch.frame.minY, "The explanation should end above the tab bar")
        XCTAssertGreaterThan(app.byID("geoTrace_label_map").frame.height, 150, "The map should keep its room")
        captureScreenshot(named: "GeoTrace_Explanation_AfterPlaces")
    }
}

/// The worst case for room: text so large that the explanation is taller than the space the
/// card can have. It must scroll to its last line, not end in "…".
@MainActor
final class GeoTraceExplanationLargeTextUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_GEOTRACE": "1"] }
    override var additionalLaunchArguments: [String] {
        ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    }

    func testAnExplanationTallerThanItsRoomScrollsToItsLastLine() {
        let text = traceAndExplain()
        waitForThePlacesOnTheMap()
        XCTAssertEqual(text.label, explanation)

        captureScreenshot(named: "GeoTrace_Explanation_LargeText_Top")
        let scroll = app.scrollViews["geoTrace_insight_scroll"]
        requireExists(scroll, message: "The explanation card should scroll")
        // Drawn at its full height, which is more than the card's room: nothing was cut to fit.
        XCTAssertGreaterThan(text.frame.height, scroll.frame.height, "At this text size the explanation should be taller than its room")

        let note = app.byID("geoTrace_insight_label_generated")
        for _ in 0 ..< 6 where !note.isHittable {
            scroll.swipeUp()
        }
        XCTAssertTrue(note.isHittable, "Scrolling should bring the note under the explanation into view")
        XCTAssertLessThanOrEqual(text.frame.maxY, scroll.frame.maxY + 1, "The explanation's last line should be in view")
        XCTAssertGreaterThan(app.byID("geoTrace_label_map").frame.height, 150, "The map should keep its room")
        captureScreenshot(named: "GeoTrace_Explanation_LargeText_End")
    }
}
