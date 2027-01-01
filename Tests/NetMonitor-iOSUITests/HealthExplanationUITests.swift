import XCTest

/// #749, with a scripted Mac writing the explanation. In Manual, so that only the test's pulls refresh.
@MainActor
final class HealthExplanationUITests: IOSUITestCase {
    override var additionalLaunchArguments: [String] { ["-autoRefreshInterval", "<integer>0</integer>"] }

    override var additionalLaunchEnvironment: [String: String] {
        [
            "UITEST_FAKE_PING": "worsens", "UITEST_FAKE_ISP": "1", "UITEST_FAKE_DEVICES": "1",
            "UITEST_MAC_INSIGHT": "answer", "UITEST_MAC_CONSENT": "agreed"
        ]
    }

    private var slowPoint: XCUIElement { app.staticTexts["Latency of 250 ms is high."].firstMatch }

    private func score(_ value: String) -> XCUIElement { app.text(carrying: "dashboard_card_healthScore", matching: value) }

    private func element(_ id: String) -> XCUIElement { app.byID("healthScore_insight_\(id)").firstMatch }

    private func scroll(to element: XCUIElement) {
        for _ in 0 ..< 6 where !(element.exists && element.isHittable) {
            app.swipeUp()
        }
    }

    private func tapExplain() {
        requireExists(score("81"), timeout: 20, message: "The first health score")
        let explain = element("button_explain")
        scroll(to: explain)
        requireExists(explain, message: "Explain should be offered").tap()
    }

    private func idle(_ seconds: TimeInterval) {
        let pause = expectation(description: "\(seconds) s")
        pause.isInverted = true
        wait(for: [pause], timeout: seconds)
    }

    private func pullDown() {
        let dashboard = app.scrollViews.firstMatch
        dashboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
            .press(forDuration: 0.1, thenDragTo: dashboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
    }

    /// The health score refreshes at most once a minute.
    private func pullForTheNewScoreAfterAMinute() {
        idle(61)
        for _ in 0 ..< 8 where !score("50").waitForExistence(timeout: 5) {
            pullDown()
        }
        requireExists(score("50"), message: "The pull should recalculate the score")
    }

    func testAnOpenExplanationStaysThroughAHealthRefresh() {
        tapExplain()
        requireExists(element("label_text"), timeout: 20, message: "The explanation")
        pullForTheNewScoreAfterAMinute()
        let explainNew = element("button_explainNew")
        scroll(to: explainNew)
        requireExists(element("label_text"), message: "The explanation should still be there")
        requireExists(element("label_outdated"), message: "It should say it describes the earlier score")
        XCTAssertFalse(slowPoint.exists, "The kept explanation has its own key points")
        attachPicture(of: app, named: "749-kept")

        requireExists(explainNew, message: "The new score should be offered").tap()
        requireExists(slowPoint, timeout: 20, message: "The new explanation's key point")
        XCTAssertTrue(element("label_outdated").waitForNonExistence(timeout: 5), "The note should go")
        attachPicture(of: app, named: "749-new")
    }

    func testLeavingTheDashboardClearsTheExplanation() {
        tapExplain()
        requireExists(element("label_text"), timeout: 20, message: "The explanation")
        tap(tab("Tools"), until: app.scrollViews["screen_tools"].firstMatch)
        tap(tab("Dashboard"), until: app.scrollViews["screen_dashboard"].firstMatch)
        let explain = element("button_explain")
        scroll(to: explain)
        requireExists(explain, message: "Explain should be offered again")
        XCTAssertFalse(element("label_text").exists, "The text should be gone")
    }

    func testAFailedExplanationStaysThroughAHealthRefresh() throws {
        app.terminate()
        app.launchEnvironment["UITEST_MAC_INSIGHT"] = "disconnect"
        try app.launchWithFixtureDevices()
        tapExplain()
        let failed = app.staticTexts["This result couldn't be explained."]
        requireExists(failed, timeout: 20, message: "The Mac drops mid-request")
        pullForTheNewScoreAfterAMinute()
        let retry = element("button_retry")
        scroll(to: retry)
        requireExists(failed, message: "The failure should still be there")
        requireExists(retry, message: "With Try Again")
        XCTAssertFalse(slowPoint.exists, "The kept explanation has its own key points")
    }

    /// #1190: Try Again while the score, already changed, is recalculated again.
    func testTryAgainDuringARecalculationSaysItDescribesTheEarlierScore() throws {
        app.terminate()
        app.launchEnvironment["UITEST_FAKE_PING"] = "worsensSlowly"
        app.launchEnvironment["UITEST_MAC_INSIGHT"] = "failsOnce"
        try app.launchWithFixtureDevices()
        tapExplain()
        requireExists(app.staticTexts["This result couldn't be explained."], timeout: 20, message: "The first one fails")
        pullForTheNewScoreAfterAMinute()
        // The third reading waits for Try Again. A second pull within the minute is ignored.
        idle(61)
        pullDown()
        pullDown()
        idle(5)
        let retry = element("button_retry")
        scroll(to: retry)
        requireExists(retry, message: "With Try Again").tap()
        requireExists(element("label_text"), timeout: 20, message: "The explanation")
        XCTAssertFalse(slowPoint.exists, "The tap came too early")
        requireExists(element("label_outdated"), timeout: 30, message: "It describes the earlier score")
        requireExists(element("button_explainNew"), timeout: 30, message: "The recalculation has finished")
        attachPicture(of: app, named: "1200-retried")
    }
}
