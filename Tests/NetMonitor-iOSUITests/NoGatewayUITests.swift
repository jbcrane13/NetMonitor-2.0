import XCTest

/// #782, in Manual so that only the test's pulls refresh, with text large enough for the badge's largest size.
@MainActor
final class NoGatewayUITests: IOSUITestCase {
    override var additionalLaunchArguments: [String] {
        ["-autoRefreshInterval", "<integer>0</integer>", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    }

    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_GATEWAY": "drops", "UITEST_FAKE_DEVICES": "1", "UITEST_FAKE_ISP": "1"]
    }

    private var replyTime: XCUIElement { app.text(carrying: "dashboard_label_network", matching: "73 ms") }

    private func pullToRefresh() {
        let dashboard = app.scrollViews.firstMatch
        dashboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
            .press(forDuration: 0.1, thenDragTo: dashboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
    }

    private func expect(_ format: String, _ value: Any, of object: Any, _ message: String) {
        let met = expectation(for: NSPredicate(format: format, argumentArray: [value]), evaluatedWith: object)
        XCTAssertEqual(XCTWaiter.wait(for: [met], timeout: 20), .completed, message)
    }

    func testTheBadgeSaysNoGatewayAfterTwoSilentRefreshesAndClearsOnAReply() throws {
        requireExists(replyTime, timeout: 20, message: "The router should answer the first refresh")
        pullToRefresh()
        XCTAssertTrue(replyTime.waitForNonExistence(timeout: 20), "The second refresh should get no reply")
        expect("label == %@", "MANUAL", of: monitoringBadge, "One miss is not enough")
        pullToRefresh()
        expect("label == %@", "NO GATEWAY", of: monitoringBadge, "After two misses")
        attachPicture(of: app.navigationBars.firstMatch, named: "782-badge")
        XCTAssertTrue(try textDrawn(in: monitoringBadge).contains("NO GATEWAY"), "The badge should show its whole word")
        pullToRefresh()
        expect("label == %@", "MANUAL", of: monitoringBadge, "A reply clears it")
    }

    private func relaunch(gateway: String) throws {
        app.terminate()
        app.launchEnvironment["UITEST_GATEWAY"] = gateway
        try app.launchWithFixtureDevices()
    }

    func testARouterThatNeverAnsweredRaisesNoAlarm() throws {
        try relaunch(gateway: "silent")
        requireExists(app.staticTexts["Gateway: timeout"].firstMatch, timeout: 20, message: "The first refresh should get no reply")
        pullToRefresh()
        pullToRefresh()
        expect("label == %@", "MANUAL", of: monitoringBadge, "A router that never answered")
        tap(tab("Tools"), until: app.scrollViews["screen_tools"].firstMatch)
        let entries = app.staticTexts.matching(NSPredicate(format: "label == 'timeout'"))
        expect("count >= %@", NSNumber(value: 3), of: entries, "All three refreshes should be logged")
    }

    func testAGuessedGatewaysReplyTimeIsADash() throws {
        try relaunch(gateway: "guessed-answers")
        let health = app.text(carrying: "dashboard_card_healthScore", matching: ".*Gateway —.*")
        requireExists(health, timeout: 20, message: "The health card's gateway time should be a dash")
        requireExists(app.text(carrying: "dashboard_label_network", matching: "—"), message: "The header's time too")
        XCTAssertFalse(replyTime.exists, "No reply time from a guess")
    }
}
