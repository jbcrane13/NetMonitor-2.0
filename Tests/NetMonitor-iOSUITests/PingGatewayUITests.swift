import XCTest

/// #783: Tools → Ping Gateway says when nothing answered and when the address is a guess.
/// `UITEST_GATEWAY` gives the app a gateway at a TEST-NET address that never answers. Nothing is sent.
@MainActor
final class PingGatewaySilentUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_GATEWAY": "silent"]
    }

    func testAGatewayThatDoesNotAnswerIsNotReportedAsConnected() {
        assertGatewayPingShows("192.0.2.1 • No reply")
    }
}

@MainActor
final class PingGatewayGuessedUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_GATEWAY": "guessed"]
    }

    func testAGuessedGatewayIsSaidToBeGuessed() {
        assertGatewayPingShows("192.0.2.1 (guessed) • No reply")
    }

    /// #918: so do the Dashboard's own gateway check in LIVE EVENTS, and its entry in Recent Activity.
    func testTheDashboardsLogSaysTheGatewayIsGuessed() {
        let event = app.staticTexts["Gateway: timeout (guessed gateway)"].firstMatch
        requireExists(event, timeout: 20, message: "LIVE EVENTS should say the gateway is guessed")
        revealWhole(event, named: "The gateway event", in: app.scrollViews.firstMatch,
                    marker: app.texts(carrying: "dashboard_card_healthScore"))
        attachPicture(of: event, named: "918-live-events")

        let tools = app.scrollViews["screen_tools"].firstMatch
        tap(tab("Tools"), until: tools)
        let entry = app.staticTexts["timeout (guessed gateway)"].firstMatch
        revealWhole(entry, named: "The entry in Recent Activity", in: tools,
                    marker: app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tools_card_'")))
        attachPicture(of: entry, named: "918-recent-activity")
    }

    /// Only the text itself: a whole screen can show the host's network name.
    private func attachPicture(of element: XCUIElement, named name: String) {
        let attachment = XCTAttachment(screenshot: element.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

extension IOSUITestCase {
    func assertGatewayPingShows(_ expected: String) {
        requireExists(app.tabBars.buttons["Tools"], message: "Tools tab should exist").tap()
        requireExists(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Ping Gateway'")).firstMatch,
                      message: "Ping Gateway should exist").tap()
        let result = app.staticTexts["tools_label_gatewayResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 20), "The gateway result should appear")
        XCTAssertEqual(result.label, expected)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "ping-gateway"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
