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
    /// On iOS 27 each row carries the card's identifier, not its own `dashboard_healthCheck_<kind>`.
    func testTheHealthChecksShowRouterAndInternet() {
        var row = app.staticTexts.firstMatch
        for label in ["Router, Your router is answering.", "Internet, The internet is reachable."] {
            row = app.staticTexts
                .matching(NSPredicate(format: "identifier == 'dashboard_card_healthChecks' AND label == %@", label))
                .firstMatch
            requireExists(row, timeout: 20, message: "The health checks should show: \(label)")
        }
        scrollToElement(row)
        captureScreenshot(named: "Dashboard_HealthChecks")
    }
}
