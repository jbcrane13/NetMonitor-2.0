import XCTest

@MainActor
final class ScheduledScanUITests: IOSUITestCase {

    func testScheduledScanSettingsIsAccessibleFromSettings() {
        openScheduledScan()

        XCTAssertTrue(
            app.navigationBars["Scheduled Scans"].exists,
            "The Scheduled Scans link in Settings should open the Scheduled Scans screen"
        )
    }

    func testScheduledScanViewHasRequiredControls() {
        openScheduledScan()

        requireExists(app.switches["settings_toggle_scheduledScan"], message: "Enable scheduled scan toggle should exist")
        requireExists(app.switches["settings_toggle_notifyNew"], message: "Alert on new devices toggle should exist")
        requireExists(app.switches["settings_toggle_notifyMissing"], message: "Alert on missing devices toggle should exist")
        requireExists(app.buttons["settings_button_scanNow"], message: "Scan Now button should exist")
    }

    func testScheduledScanToggleExists() {
        openScheduledScan()

        requireExists(app.switches["settings_toggle_scheduledScan"], message: "Enable scheduled scan toggle should exist")
    }

    func testScanNowButtonExists() {
        openScheduledScan()

        requireExists(app.buttons["settings_button_scanNow"], message: "Scan Now button should exist")
    }

    func testNotificationTogglesExist() {
        openScheduledScan()

        requireExists(app.switches["settings_toggle_notifyNew"], message: "Notify on new devices toggle should exist")
        requireExists(app.switches["settings_toggle_notifyMissing"], message: "Notify on missing devices toggle should exist")
    }

    // MARK: - Functional Tests

    func testScheduledScanToggleChangesState() {
        openScheduledScan()

        let toggle = requireExists(app.switches["settings_toggle_scheduledScan"], message: "Scheduled scan toggle must exist")
        let valueBefore = toggle.value as? String ?? ""
        toggle.flipSwitch()
        let valueAfter = toggle.value as? String ?? ""
        XCTAssertNotEqual(valueBefore, valueAfter, "Scheduled scan toggle value should change after tap")

        // Turning scanning on reveals the interval picker.
        if valueAfter == "1" {
            requireExists(app.byID("settings_picker_scanInterval"), message: "Scan interval picker should appear once scanning is on")
        }
    }

    func testScanNowButtonTriggersVisibleOutcome() {
        openScheduledScan()

        let button = requireExists(app.buttons["settings_button_scanNow"], message: "Scan Now button must exist")
        let lastScan = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Last scan:'")).firstMatch
        XCTAssertFalse(lastScan.exists, "No scan result should be shown before the first scan")

        button.tap()

        // The user sees the scan's result summary appear under the button; a scan takes about 30 s here.
        requireExists(lastScan, timeout: 120, message: "A 'Last scan:' summary should appear once Scan Now finishes")
        XCTAssertTrue(button.isEnabled, "Scan Now should be usable again after the scan")
    }

    func testNotificationToggleChangesState() {
        openScheduledScan()

        let toggle = requireExists(app.switches["settings_toggle_notifyNew"], message: "Notify-new-devices toggle must exist")
        let valueBefore = toggle.value as? String ?? ""
        toggle.flipSwitch()

        let valueAfter = toggle.value as? String ?? ""
        XCTAssertNotEqual(valueBefore, valueAfter, "Notify new devices toggle value should change after tap")
    }

    func testToggleStatePersistsAfterNavigatingAway() {
        openScheduledScan()

        let toggle = requireExists(app.switches["settings_toggle_scheduledScan"], message: "Scheduled scan toggle must exist")
        let stateBefore = toggle.value as? String ?? ""
        toggle.flipSwitch()
        let stateAfterToggle = toggle.value as? String ?? ""
        XCTAssertNotEqual(stateBefore, stateAfterToggle, "Toggle state should change immediately after tap")

        // Navigate away — back to the Settings root
        requireExists(app.navigationBars.buttons.firstMatch, message: "Back button should exist").tap()
        requireExists(app.byID("screen_settings"), message: "Settings should show after going back")

        // Return to the Scheduled Scans screen
        openScheduledScan()

        let toggleAfterReturn = requireExists(
            app.switches["settings_toggle_scheduledScan"],
            message: "Scheduled scan toggle should still exist after navigating back"
        )
        XCTAssertEqual(
            stateAfterToggle,
            toggleAfterReturn.value as? String ?? "",
            "Toggle state '\(stateAfterToggle)' should persist after navigating away and returning"
        )
    }

    // MARK: - Helpers

    /// Settings, scrolled to the Scheduled Scans link, opened. From Settings already open, just opens it.
    private func openScheduledScan() {
        let settingsScreen = app.byID("screen_settings")
        if !settingsScreen.exists {
            requireExists(app.buttons["dashboard_button_settings"], message: "Dashboard settings button should exist").tap()
            requireExists(settingsScreen, timeout: 8, message: "Settings screen should open")
        }

        let link = app.buttons["settings_link_scheduledScan"]
        app.scrollSettings(to: link)
        link.tap()
        requireExists(app.byID("screen_scheduledScan"), timeout: 8, message: "Scheduled Scans screen should open")
    }
}
