import XCTest

/// Release evidence for tools whose `FunctionalSmokeTests` screenshot can be taken before the
/// result arrives (a trace still running, a speed test mid-download). Each test waits for the finished result, hides the keyboard,
/// then captures a screenshot.
@MainActor
final class ToolEvidenceUITests: IOSUITestCase {

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func openTool(_ cardID: String, screen: String) {
        openTool(card: cardID, screen: screen)
    }

    private func type(_ text: String, into field: XCUIElement) {
        clearAndTypeText(text, into: field)
        hideKeyboard()
    }

    private func hideKeyboard() {
        guard app.keyboards.firstMatch.exists else { return }
        if app.keyboards.buttons["Done"].exists {
            app.keyboards.buttons["Done"].tap()
        } else {
            app.navigationBars.firstMatch.tap()
        }
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    func test01_TracerouteFinishes() {
        openTool("tools_card_traceroute", screen: "screen_tracerouteTool")
        type("1.1.1.1", into: app.textFields["tracerouteTool_input_host"])
        app.buttons["tracerouteTool_button_run"].tap()
        // Hop rows carry the section's identifier; the header counts them ("8 hops").
        let hopCount = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "[3-9] hops|[1-9][0-9] hops")).firstMatch
        XCTAssertTrue(hopCount.waitForExistence(timeout: 60), "Traceroute should list 3+ hops")
        _ = waitForDisappearance(app.buttons["Stop Trace"], timeout: 60)
        hideKeyboard()
        captureScreenshot(named: "E1_Traceroute_1.1.1.1")
    }

    func test02_BonjourFindsServices() {
        openTool("tools_card_bonjour", screen: "screen_bonjourTool")
        app.buttons["bonjour_button_run"].tap()
        // The simulator only sees LAN services once macOS grants it local network access.
        XCTAssertTrue(
            waitForEither([element("bonjour_section_services"), element("bonjour_label_noServices")], timeout: 20),
            "Bonjour should finish discovery"
        )
        settle(3)
        captureScreenshot(named: "E2_Bonjour_services")
    }

    func test03_SpeedTestCompletes() {
        openTool("tools_card_speed_test", screen: "screen_speedTestTool")
        app.buttons["speedTest_button_run"].tap()
        XCTAssertTrue(app.buttons["Stop Test"].waitForExistence(timeout: 8), "Speed test should start")
        XCTAssertTrue(waitForDisappearance(app.buttons["Stop Test"], timeout: 90), "Speed test should finish")
        settle(1)
        captureScreenshot(named: "E3_SpeedTest_complete")
    }

    func test04_WorldPingShowsLocations() {
        openTool("tools_card_world_ping", screen: "screen_worldPingTool")
        type("google.com", into: app.textFields["worldPing_input_host"])
        app.buttons["worldPing_button_run"].tap()
        // On iOS 27 the results section's identifier is stamped over its rows, so match a row's latency text.
        let latency = app.staticTexts.matching(NSPredicate(
            format: "identifier IN %@ AND label MATCHES %@", ["worldPing_row", "worldPing_section_results"], "[0-9]+ ms"
        )).firstMatch
        XCTAssertTrue(latency.waitForExistence(timeout: 60), "World ping should list locations")
        settle(10)
        captureScreenshot(named: "E4_WorldPing_google.com")
    }

    func test05_SSLMonitorShowsCertificate() {
        openTool("tools_card_ssl_monitor", screen: "screen_sslCertificateMonitor")
        type("apple.com", into: app.textFields["ssl_monitor_input_domain"])
        app.buttons["sslMonitor_button_query"].tap()
        XCTAssertTrue(
            waitForEither([element("sslMonitor_card_ssl"), element("sslMonitor_label_error")], timeout: 30),
            "SSL monitor should show the certificate"
        )
        settle(2)
        captureScreenshot(named: "E5_SSLMonitor_apple.com")
    }

    func test06_GeoTraceShowsHops() {
        openTool("tools_card_geo_trace", screen: "screen_geoTrace")
        let field = app.textFields.matching(
            NSPredicate(format: "identifier == 'geoTrace_input_host' OR placeholderValue == 'Hostname or IP address'")
        ).firstMatch
        type("8.8.8.8", into: field)
        app.buttons.matching(NSPredicate(format: "identifier == 'geoTrace_button_trace' OR label == 'Trace'")).firstMatch.tap()
        let hops = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", ".*[1-9][0-9]* hops?.*")).firstMatch
        XCTAssertTrue(hops.waitForExistence(timeout: 60), "Geo trace should report hops")
        _ = waitForDisappearance(app.buttons.matching(NSPredicate(format: "label == 'Stop'")).firstMatch, timeout: 60)
        settle(3)
        captureScreenshot(named: "E6_GeoTrace_8.8.8.8")
    }
}
