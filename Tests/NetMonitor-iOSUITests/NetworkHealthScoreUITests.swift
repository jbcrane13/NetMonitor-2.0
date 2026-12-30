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
        requireHealthCheck("gateway", "Router, Your router is answering.")
        scrollToElement(requireHealthCheck("internet", "Internet, The internet is reachable."))
        captureScreenshot(named: "Dashboard_HealthChecks")
    }

    @discardableResult
    private func requireHealthCheck(_ kind: String, _ label: String) -> XCUIElement {
        let identifiers = ["dashboard_healthCheck_\(kind)", "dashboard_card_healthChecks"]
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "(identifier == %@ OR identifier == %@) AND label == %@", identifiers[0], identifiers[1], label))
            .firstMatch
        return requireExists(row, timeout: 20, message: "The health checks should show: \(label)")
    }
}
