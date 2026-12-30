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
        // Not scrollToElement: it stops once the row is hittable, which a partly covered row is too.
        let top = app.navigationBars.firstMatch.frame.maxY
        let bottom = app.tabBars.firstMatch.frame.minY
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for _ in 0 ..< 12 where row.frame.minY < top || row.frame.maxY > bottom {
            // A short, held drag: no momentum to carry the row past the other bar.
            let end = middle.withOffset(CGVector(dx: 0, dy: row.frame.maxY > bottom ? -150 : 150))
            middle.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: row)
        XCTAssertEqual(XCTWaiter().wait(for: [hittable], timeout: 5), .completed, "The row should be on screen: \(label)")
        XCTAssertGreaterThanOrEqual(row.frame.minY, top, "The top of the row is covered: \(label)")
        XCTAssertLessThanOrEqual(row.frame.maxY, bottom, "The bottom of the row is covered: \(label)")
        captureScreenshot(named: "Dashboard_HealthCheck_\(kind)")
    }
}
