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

/// A staged Geo Trace with two nearby pins and one delayed, distant pin.
@MainActor
final class GeoTraceCameraUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_GEOTRACE": "1"] }

    private let tolerance: CGFloat = 16
    private var host: XCUIElement { app.textFields["geoTrace_input_host"] }
    private var trace: XCUIElement { app.buttons["geoTrace_button_trace"] }
    private var clear: XCUIElement { app.buttons["geoTrace_button_clear"] }
    private var explain: XCUIElement { app.byID("geoTrace_insight_button_explain") }
    private var map: XCUIElement {
        let typedMap = app.maps.matching(identifier: "geoTrace_label_map").firstMatch
        return typedMap.exists ? typedMap : app.byID("geoTrace_label_map")
    }

    func testPanStaysInPlaceWhenTheLateHopIsLocated() throws {
        try checkLateHopAfterGesture("Pan") { dragMap(from: 0.51, to: 0.68) }
    }

    func testPinchStaysInPlaceWhenTheLateHopIsLocated() throws {
        try checkLateHopAfterGesture("Pinch") { map.pinch(withScale: 1.4, velocity: 1) }
    }

    func testFirstTraceFitsAllPins() throws {
        startLateTrace()
        try expectFittedRoute()
    }

    func testTappingAPinStillLetsTheLateHopFit() throws {
        startLateTrace()
        _ = try anchors()
        XCTAssertFalse(explain.exists, "The late lookup must still be pending before the tap")
        pin(1).tap()
        requireExists(app.byID("geoTrace_button_deselectHop"), message: "Tapping a pin should open hop details")
        XCTAssertFalse(explain.exists, "The pin tap must finish before the late lookup")
        try expectFittedRoute()
    }

    func testSecondTraceByButtonFitsAfterPanning() throws {
        try panAwayFromFinishedRoute()
        trace.tap()
        XCTAssertTrue(waitForDisappearance(explain, timeout: 5), "A new trace must clear the previous result")
        try expectFittedRoute()
    }

    func testSecondTraceByReturnFitsAfterPanning() throws {
        try panAwayFromFinishedRoute()
        host.tap()
        host.typeText("\n")
        XCTAssertTrue(waitForDisappearance(explain, timeout: 5), "A new trace must clear the previous result")
        try expectFittedRoute()
    }

    func testClearThenTraceFitsAfterPanning() throws {
        try panAwayFromFinishedRoute()
        clear.tap()
        XCTAssertTrue(waitForDisappearance(clear, timeout: 5))
        trace.tap()
        XCTAssertTrue(waitForDisappearance(explain, timeout: 5), "A new trace must clear the previous result")
        try expectFittedRoute()
    }

    private func checkLateHopAfterGesture(_ name: String, gesture: () -> Void) throws {
        startLateTrace()
        let beforeGesture = try anchors()
        gesture()
        let afterGesture = try anchors()
        XCTAssertGreaterThan(drift(from: beforeGesture, to: afterGesture), tolerance, "The gesture must move the camera")
        let cameraAfterGesture = try camera()
        attachMap("GeoTrace_\(name)_BeforeLateHop")
        XCTAssertFalse(explain.exists, "The late lookup must still be pending after the gesture")
        requireExists(explain, timeout: 45, message: "The last lookup should finish, even if its pin is out of view")
        attachMap("GeoTrace_\(name)_AfterLateHop")
        XCTAssertLessThanOrEqual(
            try cameraDrift(from: cameraAfterGesture, to: camera()), tolerance,
            "The late hop must leave the camera's centre and zoom where the gesture put them"
        )
    }

    private func startLateTrace() {
        openTool(card: "tools_card_geo_trace", screen: "screen_geoTrace")
        clearAndTypeText("late.example", into: host)
        trace.tap()
        requireExists(clear, timeout: 10, message: "The fake hop stream should finish while the late location is pending")
    }

    private func panAwayFromFinishedRoute() throws {
        startLateTrace()
        try expectFittedRoute()
        // Move far enough that a stale camera cannot accidentally pass the next fit check.
        for _ in 0..<3 where isVisible(pin(1)) {
            dragMap(from: 0.25, to: 0.80)
        }
        XCTAssertTrue(waitForDisappearance(pin(1), timeout: 3) || !isVisible(pin(1)), "The old viewport must lose the first pin")
    }

    private func expectFittedRoute() throws {
        requireExists(explain, timeout: 45, message: "All fixture locations should finish")
        requireExists(pin(3), timeout: 8, message: "The distant third pin should be framed")
        _ = try anchors()
        XCTAssertTrue(isVisible(pin(3)), "The far pin must be inside the map frame")
    }

    private func dragMap(from: CGFloat, to: CGFloat) {
        let start = map.coordinate(withNormalizedOffset: CGVector(dx: from, dy: 0.68))
        let end = map.coordinate(withNormalizedOffset: CGVector(dx: to, dy: 0.68))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    private func pin(_ number: Int) -> XCUIElement { app.byID("geoTrace_label_annotation\(number)") }

    private func isVisible(_ element: XCUIElement) -> Bool {
        element.exists && map.frame.contains(CGPoint(x: element.frame.midX, y: element.frame.midY))
    }

    private struct Anchors {
        let midpoint: CGPoint
        let vector: CGVector
    }

    private func anchors() throws -> Anchors {
        let first = pin(1)
        let second = pin(2)
        requireExists(first, timeout: 8, message: "The first anchor pin should be placed")
        requireExists(second, timeout: 8, message: "The second anchor pin should be placed")
        let frame = map.frame
        let firstFrame = first.frame
        let secondFrame = second.frame
        XCTAssertFalse(frame.isEmpty || firstFrame.isEmpty || secondFrame.isEmpty, "The runtime must expose map and pin frames")
        XCTAssertTrue(isVisible(first) && isVisible(second), "Both anchors must be on the map")
        return Anchors(
            midpoint: CGPoint(
                x: (firstFrame.midX + secondFrame.midX) / 2 - frame.midX,
                y: (firstFrame.midY + secondFrame.midY) / 2 - frame.midY
            ),
            vector: CGVector(dx: secondFrame.midX - firstFrame.midX, dy: secondFrame.midY - firstFrame.midY)
        )
    }

    private func drift(from first: Anchors, to second: Anchors) -> CGFloat {
        let centre = hypot(second.midpoint.x - first.midpoint.x, second.midpoint.y - first.midpoint.y)
        let vector = hypot(second.vector.dx - first.vector.dx, second.vector.dy - first.vector.dy)
        return max(centre, vector)
    }

    /// What the map says it covers. The pins can't show the camera across the late hop: until the Explain card
    /// appears the map also runs behind the keyboard, so the middle of what shows isn't the camera's centre.
    /// `fullRegion` includes that hidden part. The value's `center`, `region` and `altitude` leave it out.
    private struct MapValue: Decodable {
        struct Region: Decodable {
            let north: Double
            let south: Double
            let east: Double
            let west: Double
        }

        let fullRegion: Region
    }

    private func camera() throws -> MapValue.Region {
        let value = try XCTUnwrap(app.maps.firstMatch.value as? String, "The map should report what it covers")
        return try JSONDecoder().decode(MapValue.self, from: Data(value.utf8)).fullRegion
    }

    /// How far the camera's centre moved, or its zoom changed the map's width, in points.
    private func cameraDrift(from first: MapValue.Region, to second: MapValue.Region) -> CGFloat {
        // The map is a Mercator one: the middle row isn't the middle latitude.
        func row(_ latitude: Double) -> Double { asinh(tan(latitude * .pi / 180)) * 180 / .pi }
        let across = (second.east + second.west - first.east - first.west) / 2
        let down = (row(second.north) + row(second.south) - row(first.north) - row(first.south)) / 2
        let zoom = (second.east - second.west) - (first.east - first.west)
        return max(hypot(across, down), abs(zoom)) * map.frame.width / (first.east - first.west)
    }

    private func attachMap(_ name: String) {
        let attachment = XCTAttachment(screenshot: map.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
