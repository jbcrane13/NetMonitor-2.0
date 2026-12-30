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
    func testTheHealthChecksShowRouterAndInternet() {
        for (kind, message) in [("gateway", "Your router is answering."), ("internet", "The internet is reachable.")] {
            let row = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "dashboard_healthCheck_\(kind)", message))
                .firstMatch
            requireExists(row, timeout: 20, message: "The \(kind) check should say: \(message)")
        }
        scrollToElement(app.byID("dashboard_healthCheck_internet"))
        captureScreenshot(named: "Dashboard_HealthChecks")
    }
}
