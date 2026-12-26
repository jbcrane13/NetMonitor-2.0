import XCTest

/// Functional companion tests for SettingsUITests.
///
/// Tests verify **outcomes** of settings interactions: toggle persistence,
/// stepper value changes, alert confirmation flows, and navigation.
/// Existing tests in SettingsUITests are NOT modified.
@MainActor
final class SettingsFunctionalUITests: IOSUITestCase {

    // MARK: - Helpers

    private func ui(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    private func navigateToSettings() {
        let settingsButton = app.buttons["dashboard_button_settings"]
        requireExists(settingsButton, timeout: 5, message: "Settings gear button should exist on dashboard")
        settingsButton.tap()
        requireExists(ui("screen_settings"), timeout: 8, message: "Settings screen should appear")
    }

    // MARK: - 1. Toggle Background Refresh -> Navigate Away -> Return -> Verify Persisted

    func testBackgroundRefreshTogglePersistsAcrossNavigation() {
        navigateToSettings()

        let toggle = app.switches["settings_toggle_backgroundRefresh"]
        app.scrollSettings(to: toggle)

        // Capture initial state
        let initialValue = toggle.value as? String ?? ""

        // Toggle state
        toggle.flipSwitch()
        let toggledValue = toggle.value as? String ?? ""
        XCTAssertNotEqual(initialValue, toggledValue,
                         "Background refresh toggle should change state after tap")

        // Navigate away to dashboard
        let backButton = app.navigationBars.buttons.firstMatch
        requireExists(backButton, message: "Back button should exist from settings")
        backButton.tap()
        requireExists(ui("screen_dashboard"), timeout: 5,
                      message: "Dashboard should appear after navigating back")

        // Return to settings
        navigateToSettings()

        // Verify toggle state persisted
        let toggleAfterReturn = app.switches["settings_toggle_backgroundRefresh"]
        app.scrollSettings(to: toggleAfterReturn)

        let persistedValue = toggleAfterReturn.value as? String ?? ""
        XCTAssertEqual(toggledValue, persistedValue,
                      "Background refresh toggle state should persist after navigation round-trip")

        // Restore original state
        toggleAfterReturn.flipSwitch()

        captureScreenshot(named: "Settings_TogglePersistence")
    }

    // MARK: - 2. Ping Count Stepper -> Value Updates

    func testPingCountStepperChangesValue() {
        navigateToSettings()

        let stepper = app.settingsStepper("settings_stepper_pingCount")
        app.scrollSettings(to: stepper.control)
        let valueBefore = stepper.shownValue
        XCTAssertFalse(valueBefore.isEmpty, "Ping count stepper should show a value")

        stepper.increment.tap()
        XCTAssertEqual(Int(stepper.shownValue), (Int(valueBefore) ?? 0) + 1,
                       "Ping count should go up by one after tapping increment (was \(valueBefore))")

        // Decrement to restore
        stepper.decrement.tap()
        XCTAssertEqual(stepper.shownValue, valueBefore, "Ping count should return to \(valueBefore) after tapping decrement")

        captureScreenshot(named: "Settings_PingCountStepper")
    }

    // MARK: - 3. Clear History -> Confirm Alert -> Verify Cleared

    func testClearHistoryConfirmAlertAndAction() {
        navigateToSettings()

        let clearButton = app.buttons["settings_button_clearHistory"]
        app.scrollSettings(to: clearButton)
        clearButton.tap()

        // Confirmation alert should appear with both buttons
        let alert = app.alerts["Clear History"]
        requireExists(alert, timeout: 3, message: "Clear History confirmation alert should appear")
        requireExists(alert.buttons["Cancel"], message: "Alert should have Cancel button")
        let confirmButton = requireExists(alert.buttons["Clear"], message: "Alert should have a Clear button")

        // Tap confirm to actually clear
        confirmButton.tap()
        XCTAssertTrue(
            waitForDisappearance(alert, timeout: 3),
            "Alert should dismiss after confirming clear"
        )

        // Settings screen should still be visible (not crashed)
        requireExists(ui("screen_settings"), timeout: 3,
                      message: "Settings screen should remain visible after clearing history")

        captureScreenshot(named: "Settings_ClearHistory")
    }

    // MARK: - 4. Acknowledgements Navigation

    func testAcknowledgementsNavigationAndContent() {
        navigateToSettings()

        let ackLink = app.buttons["settings_link_acknowledgements"]
        app.scrollSettings(to: ackLink)
        ackLink.tap()

        // Verify acknowledgements screen appears with content
        requireExists(app.navigationBars["Acknowledgements"], timeout: 5,
                      message: "Acknowledgements screen should appear after tapping link")

        // #716: the packages the app ships are listed with their notices.
        // The row's texts carry its identifier too, so ask for the button.
        let notice = requireExists(app.buttons["acknowledgements_item_zipfoundation"], timeout: 5,
                                   message: "ZIPFoundation's notice should be listed")
        for _ in 0 ..< 5 where !notice.isHittable {
            app.swipeUp()
        }
        notice.tap()
        let permission = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Permission is hereby granted'"))
        requireExists(permission.firstMatch, timeout: 5, message: "The full MIT permission text should be shown")
        app.navigationBars.buttons.firstMatch.tap()

        // FUNCTIONAL: verify it has actual content beyond just the title
        let contentTexts = app.staticTexts.matching(
            NSPredicate(format: "label != '' AND label != 'Acknowledgements'")
        )
        XCTAssertGreaterThan(contentTexts.count, 0,
                            "Acknowledgements screen should display license/framework content, not be empty")

        // FUNCTIONAL: verify back navigation works
        let backButton = requireExists(app.navigationBars.buttons.firstMatch,
                                       message: "Back button should exist on the Acknowledgements screen")
        backButton.tap()
        requireExists(ui("screen_settings"), timeout: 5,
                      message: "Should navigate back to settings from acknowledgements")

        captureScreenshot(named: "Settings_Acknowledgements")
    }

    // MARK: - 5. Port Scan Timeout Stepper Interaction

    func testPortScanTimeoutStepperChangesValue() {
        navigateToSettings()

        let stepper = app.settingsStepper("settings_stepper_portScanTimeout")
        app.scrollSettings(to: stepper.control)
        let valueBefore = stepper.shownValue
        XCTAssertFalse(valueBefore.isEmpty, "Port scan timeout stepper should show a value")

        stepper.increment.tap()
        let valueAfter = stepper.shownValue
        XCTAssertNotEqual(valueBefore, valueAfter, "Port scan timeout should change after increment")

        // FUNCTIONAL: the new value should persist after navigating away and back
        let backButton = requireExists(app.navigationBars.buttons.firstMatch,
                                       message: "Back button should exist from settings")
        backButton.tap()
        requireExists(ui("screen_dashboard"), timeout: 5,
                      message: "Dashboard should appear after navigating back")
        navigateToSettings()

        let stepperAfterReturn = app.settingsStepper("settings_stepper_portScanTimeout")
        app.scrollSettings(to: stepperAfterReturn.control)
        XCTAssertEqual(valueAfter, stepperAfterReturn.shownValue,
                       "Port scan timeout value should persist after navigation round-trip")

        // Restore
        stepperAfterReturn.decrement.tap()
        XCTAssertEqual(stepperAfterReturn.shownValue, valueBefore, "Port scan timeout should return to \(valueBefore)")

        captureScreenshot(named: "Settings_PortScanTimeout")
    }

    // MARK: - 6. High Latency Alert Toggle Reveals Threshold

    func testHighLatencyToggleRevealsThresholdControl() {
        navigateToSettings()

        let toggle = app.switches["settings_toggle_highLatencyAlert"]
        app.scrollSettings(to: toggle)

        // Turn on if currently off
        if (toggle.value as? String) == "0" {
            toggle.flipSwitch()
        }

        // Threshold stepper should now be visible
        let thresholdStepper = app.steppers["settings_stepper_highLatencyThreshold"]
        XCTAssertTrue(
            thresholdStepper.waitForExistence(timeout: 3),
            "High latency threshold stepper should appear when alert toggle is ON"
        )

        // FUNCTIONAL: threshold stepper should be interactive
        let incrementButton = app.buttons["settings_stepper_highLatencyThreshold-Increment"]
        requireExists(incrementButton, timeout: 3, message: "Threshold stepper should have an increment button")
        let valueBefore = thresholdStepper.value as? String
        incrementButton.tap()
        let valueAfter = thresholdStepper.value as? String
        XCTAssertNotEqual(valueBefore, valueAfter,
                          "High latency threshold value should change after increment")
        // Restore
        app.buttons["settings_stepper_highLatencyThreshold-Decrement"].tap()

        captureScreenshot(named: "Settings_HighLatencyThreshold")

        // Turn off to verify stepper disappears
        toggle.flipSwitch()
        let disappeared = waitForDisappearance(thresholdStepper, timeout: 3)
        XCTAssertTrue(disappeared,
                      "Threshold stepper should disappear when high latency alert is toggled OFF")
    }

    // MARK: - 7. DNS Server Field Accepts Input

    func testDNSServerFieldAcceptsInput() {
        navigateToSettings()

        let dnsField = app.textFields["settings_textfield_dnsServer"]
        requireExists(dnsField, timeout: 5, message: "DNS server text field should exist")

        clearAndTypeText("8.8.8.8", into: dnsField)

        let fieldValue = dnsField.value as? String ?? ""
        XCTAssertTrue(fieldValue.contains("8.8.8.8"),
                     "DNS server field should contain typed value '8.8.8.8', got '\(fieldValue)'")

        // FUNCTIONAL: verify DNS value persists after navigation round-trip
        let backButton = requireExists(app.navigationBars.buttons.firstMatch,
                                       message: "Back button should exist from settings")
        backButton.tap()
        requireExists(ui("screen_dashboard"), timeout: 5,
                      message: "Dashboard should appear after navigating back")
        navigateToSettings()

        let dnsFieldAfterReturn = app.textFields["settings_textfield_dnsServer"]
        app.scrollSettings(to: dnsFieldAfterReturn)
        let returnedValue = dnsFieldAfterReturn.value as? String ?? ""
        XCTAssertTrue(returnedValue.contains("8.8.8.8"),
                      "DNS server field should persist value '8.8.8.8' after navigation, got '\(returnedValue)'")

        // Clear it
        clearAndTypeText("", into: dnsFieldAfterReturn)

        captureScreenshot(named: "Settings_DNSServerField")
    }

    // The New Device Alert toggle test was removed with the control (merge 4abf6da3 dropped it; ticket 687), and so was the
    // "Color Scheme" picker test: iOS has no colour-scheme picker (8dd770c8 added it, merge 4abf6da3 dropped it, and
    // NetMonitor-iOS/App/AGENTS.md locks iOS to dark mode). The Accent Color picker is covered by
    // SettingsUITests.testAccentColorPickerExistsAndIsTappable.

    // MARK: - 10. Clear Cache Button Interaction

    func testClearCacheButtonInteraction() {
        navigateToSettings()

        let clearCacheButton = app.buttons["settings_button_clearCache"]
        app.scrollSettings(to: clearCacheButton)
        clearCacheButton.tap()

        // Confirmation alert with a confirm and a cancel button
        let alert = app.alerts["Clear All Cached Data"]
        requireExists(alert, timeout: 3, message: "Clear All Cached Data confirmation alert should appear")
        requireExists(alert.buttons["Cancel"], message: "Alert should have Cancel button")
        let confirmButton = requireExists(alert.buttons["Clear All"], message: "Alert should have a Clear All button")
        confirmButton.tap()
        XCTAssertTrue(
            waitForDisappearance(alert, timeout: 3),
            "Alert should dismiss after confirming cache clear"
        )

        // FUNCTIONAL: settings screen should remain fully functional after cache clear
        requireExists(ui("screen_settings"), timeout: 3,
                      message: "Settings screen should remain functional after clearing cache")

        captureScreenshot(named: "Settings_ClearCache")
    }
}
