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
        scrollToElement(row)
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: row)
        XCTAssertEqual(XCTWaiter().wait(for: [hittable], timeout: 5), .completed, "The row should be on screen: \(label)")
        // Hittable is true for a partly covered row too, so the whole row must lie between the bars.
        XCTAssertGreaterThanOrEqual(row.frame.minY, app.navigationBars.firstMatch.frame.maxY, "The top of the row is covered: \(label)")
        XCTAssertLessThanOrEqual(row.frame.maxY, app.tabBars.firstMatch.frame.minY, "The bottom of the row is covered: \(label)")
        captureScreenshot(named: "Dashboard_HealthCheck_\(kind)")
    }
}
