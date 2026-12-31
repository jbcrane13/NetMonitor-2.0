import XCTest

@MainActor
final class NetworkHealthScoreUITests: IOSUITestCase {

    func testHealthScoreCardAppearsOnDashboard() {
        // Dashboard is the default tab
        requireExists(
            app.byID("dashboard_card_healthScore"),
            timeout: 8,
            message: "Health score card should be visible on dashboard"
        )
    }

    /// #1136: the card's gateway time, here a routed gateway's.
    func testTheHealthScoreCardShowsTheGatewaysReplyTime() {
        requireExists(app.text(carrying: "dashboard_card_healthScore", matching: ".*Gateway 73ms.*"), timeout: 20,
                      message: "The card should show the gateway's reply time")
    }

    /// The rows behind the score. Under UI tests the pings are stand-ins, so both answer (#1026).
    /// On iOS 27 each row carries the card's identifier instead of its own.
    func testTheHealthChecksShowRouterAndInternet() {
        showHealthCheck("gateway", "Router, Your router is answering.")
        showHealthCheck("internet", "Internet, The internet is reachable.")
    }

    /// Finds the row, brings it on screen and captures it. One row at a time: a swipe can push the
    /// first off the top before the second is in reach.
    private func showHealthCheck(_ kind: String, _ label: String) {
        let identifiers = ["dashboard_healthCheck_\(kind)", "dashboard_card_healthChecks"]
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "(identifier == %@ OR identifier == %@) AND label == %@", identifiers[0], identifiers[1], label))
            .firstMatch
        requireExists(row, timeout: 20, message: "The health checks should show: \(label)")
        revealWhole(row, named: label, in: app.scrollViews.matching(identifier: "screen_dashboard").firstMatch, marker: app.staticTexts)
        let top = app.navigationBars.firstMatch.frame.maxY
        let bottom = app.tabBars.firstMatch.frame.minY
        XCTAssertGreaterThanOrEqual(row.frame.minY, top, "The top of the row is covered: \(label)")
        XCTAssertLessThanOrEqual(row.frame.maxY, bottom, "The bottom of the row is covered: \(label)")
        captureScreenshot(named: "Dashboard_HealthCheck_\(kind)")
    }
}
