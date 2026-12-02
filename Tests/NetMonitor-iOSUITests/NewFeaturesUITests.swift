import XCTest

@MainActor
final class NewFeaturesUITests: IOSUITestCase {

    // MARK: - Onboarding Flow (#72)

    func testOnboardingNotShownForExistingUsers() {
        // The base class launches with --uitesting-reset which sets hasCompletedOnboarding=true
        // The onboarding sheet should NOT appear on the dashboard
        let skipButton = app.buttons["onboarding_button_skip"]
        let continueButton = app.buttons["onboarding_button_continue"]
        XCTAssertFalse(skipButton.waitForExistence(timeout: 3),
                       "Onboarding skip button should not appear when hasCompletedOnboarding is set")
        XCTAssertFalse(continueButton.waitForExistence(timeout: 1),
                       "Onboarding continue button should not appear for existing users")
    }

    // MARK: - Dashboard OfflineBanner (#65)

    func testOfflineBannerDoesNotAppearWhenConnected() {
        // Banner only shows when offline — when connected, it must not appear
        requireExists(app.byID("screen_dashboard"),
                      message: "Dashboard should be visible")
        let banner = app.descendants(matching: .any)["dashboard_label_offline"]
        XCTAssertFalse(banner.waitForExistence(timeout: 3),
                       "Offline banner should not appear when the device is connected")
    }

    // MARK: - Speed Test Quick Card (#68)

    func testSpeedTestCardExistsOnDashboard() {
        let card = app.byID("dashboard_card_speedTest")
        scrollToElement(card)
        requireExists(card, timeout: 8, message: "Speed Test quick card should exist on the dashboard")
    }

    func testSpeedTestCardNavigatesToSpeedTestScreen() {
        let card = app.byID("dashboard_card_speedTest")
        scrollToElement(card)
        guard card.waitForExistence(timeout: 8) else {
            XCTFail("Speed Test card did not appear within timeout")
            return
        }
        card.tap()
        requireExists(app.byID("screen_speedTestTool"), timeout: 10,
                      message: "Tapping Speed Test card should navigate to the Speed Test tool screen")
    }

    // MARK: - Device Detail Share Button (#71)

    func testShareButtonExistsInDeviceDetail() {
        // Navigate to Network Map and tap the first available device row
        app.tabBars.buttons["Map"].tap()
        requireExists(app.byID("screen_networkMap"), timeout: 8,
                      message: "Network Map screen should appear")

        let deviceRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'networkMap_row_'"))
            .firstMatch
        requireExists(deviceRow, timeout: 10, message: "The Network Map should list a device row to open")
        deviceRow.tap()

        requireExists(app.byID("deviceDetail_button_share"), timeout: 8,
                      message: "Share button should appear in the device detail toolbar")
    }

    // The Color Scheme picker test (#80) was removed with the control: iOS has no colour-scheme picker
    // (5bf2f2ed: "The color scheme picker (light/dark mode) is only on macOS"; `git grep settings_picker_colorScheme
    // -- NetMonitor-iOS` finds nothing).

    // MARK: - New Device Alert Toggle (#67)

    func testNewDeviceAlertToggleExistsAndToggles() {
        requireExists(app.buttons["dashboard_button_settings"],
                      message: "Settings button should exist").tap()
        requireExists(app.byID("screen_settings"), timeout: 8,
                      message: "Settings screen should appear")

        let toggle = app.switches["settings_toggle_newDeviceAlert"]
        app.scrollSettings(to: toggle)

        // FUNCTIONAL: toggle it and verify state changes
        let initialValue = toggle.value as? String
        toggle.flipSwitch()
        let newValue = toggle.value as? String
        XCTAssertNotEqual(initialValue, newValue,
                          "New Device Alert toggle state should change after tap")
    }

    // The Network Map topology test (#76) was removed with the view: d8d3f193 ("remove topology map visual from
    // NetworkMapView") deleted it, and `git grep networkMap_topology -- NetMonitor-iOS` finds nothing.

    // MARK: - Network Profile Menu (#78)

    func testNetworkProfileMenuExistsInNetworkMap() {
        app.tabBars.buttons["Map"].tap()
        requireExists(app.byID("screen_networkMap"), timeout: 8,
                      message: "Network Map screen should appear")

        let menuButton = app.descendants(matching: .any)["networkMap_menu_networks"]
        requireExists(menuButton, timeout: 5,
                      message: "Network profile menu button should exist in the Network Map toolbar")
    }
}
