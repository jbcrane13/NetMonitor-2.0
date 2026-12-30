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
