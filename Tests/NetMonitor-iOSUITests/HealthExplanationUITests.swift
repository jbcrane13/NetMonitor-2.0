import XCTest

/// #749, with a scripted Mac writing the explanation. In Manual, so that only the test's pulls refresh.
@MainActor
final class HealthExplanationUITests: IOSUITestCase {
    override var additionalLaunchArguments: [String] { ["-autoRefreshInterval", "<integer>0</integer>"] }

    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_PING": "worsens", "UITEST_MAC_INSIGHT": "answer", "UITEST_MAC_CONSENT": "agreed"]
    }

    private var slowPoint: XCUIElement { app.staticTexts["Latency of 250 ms is high."].firstMatch }

    private func score(_ value: String) -> XCUIElement { app.text(carrying: "dashboard_card_healthScore", matching: value) }

    private func element(_ id: String) -> XCUIElement { app.byID("healthScore_insight_\(id)").firstMatch }

    private func scroll(to element: XCUIElement) {
        for _ in 0 ..< 6 where !(element.exists && element.isHittable) {
            app.swipeUp()
        }
    }

    func testAnOpenExplanationStaysThroughAHealthRefresh() {
        requireExists(score("81"), timeout: 20, message: "The first health score")
        // The health score refreshes at most once a minute.
        let minute = expectation(description: "a minute since the first score")
        minute.isInverted = true
        let explain = element("button_explain")
        scroll(to: explain)
        requireExists(explain, message: "Explain should be offered").tap()
        requireExists(element("label_text"), timeout: 20, message: "The explanation")
        wait(for: [minute], timeout: 61)

        let dashboard = app.scrollViews.firstMatch
        for _ in 0 ..< 8 where !score("50").waitForExistence(timeout: 5) {
            dashboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
                .press(forDuration: 0.1, thenDragTo: dashboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)))
        }
        requireExists(score("50"), message: "The pull should recalculate the score")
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
}
