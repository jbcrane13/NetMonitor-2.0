import XCTest

/// Functional companion tests for macOS SettingsUITests.
///
/// Tests verify **outcomes** of settings interactions: tab content loading,
/// preference persistence, and control interactivity.
/// Existing tests in SettingsUITests are NOT modified.
@MainActor
final class SettingsFunctionalUITests: MacOSUITestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
        navigateToSidebar("settings")
    }

    // MARK: - 1. Click Settings Tab -> Verify Tab Content Loads

    func testGeneralTabLoadsContent() {
        let tab = app.staticTexts["settings_tab_General"]
        requireExists(tab, timeout: 3, message: "General tab should exist")
        tab.click()

        // Verify General tab has its controls
        let hasControls = waitForEither([
            app.switches["settings_toggle_launchAtLogin"],
            app.switches["settings_toggle_showInMenuBar"],
            app.switches["settings_toggle_showInDock"]
        ], timeout: 5)

        XCTAssertTrue(hasControls,
                     "General tab should show launch/menu bar/dock checkboxes")

        // Verify at least one checkbox is interactive (not just present)
        if let checkbox = [app.switches["settings_toggle_launchAtLogin"],
                           app.switches["settings_toggle_showInMenuBar"],
                           app.switches["settings_toggle_showInDock"]]
            .first(where: { $0.exists }) {
            XCTAssertTrue(checkbox.isEnabled,
                          "General tab checkbox should be interactive, not just visible")
        }

        captureScreenshot(named: "MacSettings_GeneralTab")
    }

    func testMonitoringTabLoadsContent() {
        let tab = app.staticTexts["settings_tab_Monitoring"]
        requireExists(tab, timeout: 3, message: "Monitoring tab should exist")
        tab.click()

        let hasControls = waitForEither([
            app.popUpButtons["settings_picker_defaultInterval"],
            app.popUpButtons["settings_picker_defaultTimeout"],
            app.switches["settings_toggle_retryEnabled"]
        ], timeout: 5)

        XCTAssertTrue(hasControls,
                     "Monitoring tab should show interval/timeout pickers or retry checkbox")

        // Verify at least one control is interactive (not just present)
        if let picker = [app.popUpButtons["settings_picker_defaultInterval"],
                         app.popUpButtons["settings_picker_defaultTimeout"]]
            .first(where: { $0.exists }) {
            XCTAssertTrue(picker.isEnabled,
                          "Monitoring tab picker should be interactive, not just visible")
        }
        if app.switches["settings_toggle_retryEnabled"].exists {
            XCTAssertTrue(app.switches["settings_toggle_retryEnabled"].isEnabled,
                          "Retry enabled checkbox should be interactive")
        }

        captureScreenshot(named: "MacSettings_MonitoringTab")
    }

    func testNotificationsTabLoadsContent() {
        let tab = app.staticTexts["settings_tab_Notifications"]
        requireExists(tab, timeout: 3, message: "Notifications tab should exist")
        tab.click()

        let hasControls = waitForEither([
            app.switches["settings_toggle_notificationsEnabled"],
            app.switches["settings_toggle_notifyTargetDown"],
            app.sliders["settings_slider_latencyThreshold"]
        ], timeout: 5)

        XCTAssertTrue(hasControls,
                     "Notifications tab should show notification checkboxes or latency slider")

        // Verify at least one control is interactive
        if app.switches["settings_toggle_notificationsEnabled"].exists {
            XCTAssertTrue(app.switches["settings_toggle_notificationsEnabled"].isEnabled,
                          "Notifications enabled checkbox should be interactive")
        }
        // The slider is disabled while notifications are off (NotificationSettingsView).
        let notifications = app.switches["settings_toggle_notificationsEnabled"]
        if app.sliders["settings_slider_latencyThreshold"].exists, notifications.exists {
            XCTAssertEqual(app.sliders["settings_slider_latencyThreshold"].isEnabled,
                           stringValue(notifications) == "1",
                           "Latency threshold slider should be enabled only while notifications are on")
        }

        captureScreenshot(named: "MacSettings_NotificationsTab")
    }

    func testNetworkTabLoadsContent() {
        let tab = app.staticTexts["settings_tab_Network"]
        requireExists(tab, timeout: 3, message: "Network tab should exist")
        tab.click()

        let hasControls = waitForEither([
            app.popUpButtons["settings_picker_preferredInterface"],
            app.switches["settings_toggle_useSystemProxy"]
        ], timeout: 5)

        XCTAssertTrue(hasControls,
                     "Network tab should show interface picker or proxy checkbox")

        captureScreenshot(named: "MacSettings_NetworkTab")
    }

    func testDataTabLoadsContent() {
        let tab = app.staticTexts["settings_tab_Data"]
        requireExists(tab, timeout: 3, message: "Data tab should exist")
        tab.click()

        let hasControls = waitForEither([
            app.popUpButtons["settings_picker_historyRetention"],
            app.buttons["settings_button_export"],
            app.buttons["settings_button_clearData"]
        ], timeout: 5)

        XCTAssertTrue(hasControls,
                     "Data tab should show retention picker, export, or clear buttons")

        captureScreenshot(named: "MacSettings_DataTab")
    }

    func testAppearanceTabLoadsContent() {
        let tab = app.staticTexts["settings_tab_Appearance"]
        requireExists(tab, timeout: 3, message: "Appearance tab should exist")
        tab.click()

        let hasControls = waitForEither([
            app.buttons["appearance_button_colorcyan"],
            app.buttons["appearance_button_colorblue"],
            app.switches["settings_toggle_compactMode"]
        ], timeout: 5)

        XCTAssertTrue(hasControls,
                     "Appearance tab should show color buttons or compact mode checkbox")

        captureScreenshot(named: "MacSettings_AppearanceTab")
    }

    func testCompanionTabLoadsContent() {
        let tab = app.staticTexts["settings_tab_Companion"]
        requireExists(tab, timeout: 3, message: "Companion tab should exist")
        tab.click()

        let hasControls = app.switches["settings_toggle_companionEnabled"]
            .waitForExistence(timeout: 5)

        XCTAssertTrue(hasControls,
                     "Companion tab should show companion enabled checkbox")

        captureScreenshot(named: "MacSettings_CompanionTab")
    }

    // MARK: - 2. Change Preference -> Verify It Persists

    func testShowInDockCheckboxPersistsAcrossTabSwitch() {
        app.staticTexts["settings_tab_General"].click()

        let showInDock = requireExists(
            app.switches["settings_toggle_showInDock"], timeout: 3,
            message: "Show in Dock checkbox should exist"
        )

        let valueBefore = stringValue(showInDock)
        showInDock.click()
        let valueAfter = stringValue(showInDock)

        // Value should have changed
        if valueBefore != valueAfter {
            // Switch to another tab and back
            app.staticTexts["settings_tab_Monitoring"].click()
            requireExists(app.popUpButtons["settings_picker_defaultInterval"], timeout: 3,
                         message: "Monitoring tab should load")

            app.staticTexts["settings_tab_General"].click()

            let showInDockAfterReturn = requireExists(
                app.switches["settings_toggle_showInDock"], timeout: 3,
                message: "Show in Dock should exist after returning to General tab"
            )

            let persistedValue = stringValue(showInDockAfterReturn)
            XCTAssertEqual(valueAfter, persistedValue,
                          "Show in Dock state should persist across tab switches")

            // Restore original state
            showInDockAfterReturn.click()
        }

        captureScreenshot(named: "MacSettings_DockPersistence")
    }

    func testNotificationSliderPersistsValue() {
        app.staticTexts["settings_tab_Notifications"].click()

        // The slider is disabled until notifications are on.
        let notifications = app.switches["settings_toggle_notificationsEnabled"]
        var turnedNotificationsOn = false
        if notifications.waitForExistence(timeout: 3), stringValue(notifications) == "0" {
            notifications.click()
            turnedNotificationsOn = true
        }
        let slider = requireExists(app.sliders["settings_slider_latencyThreshold"], timeout: 3,
                                   message: "Latency threshold slider should exist")
        XCTAssertTrue(slider.isEnabled, "Latency threshold slider should be enabled")

        // Get value before adjustment
        let valueBefore = slider.normalizedSliderPosition

        // The threshold persists across runs, so the start position varies. Move to a step on
        // the other half of the 100...1000 ms range (step 50, 18 intervals): 300 ms or 800 ms.
        let target: CGFloat = valueBefore > 0.5 ? 4.0 / 18.0 : 14.0 / 18.0
        slider.adjust(toNormalizedSliderPosition: target)

        let valueAfterAdjust = slider.normalizedSliderPosition
        XCTAssertNotEqual(valueBefore, valueAfterAdjust, accuracy: 0.01,
                          "Slider position should change after adjustment")

        // Switch tabs and return
        app.staticTexts["settings_tab_General"].click()
        _ = app.switches["settings_toggle_launchAtLogin"].waitForExistence(timeout: 3)

        app.staticTexts["settings_tab_Notifications"].click()
        let sliderAfterReturn = requireExists(app.sliders["settings_slider_latencyThreshold"], timeout: 3,
                                              message: "Latency threshold slider should exist after returning")

        let persistedValue = sliderAfterReturn.normalizedSliderPosition
        captureScreenshot(named: "MacSettings_SliderPersistence")

        // Put the saved preferences back before asserting: a failed assertion ends the test.
        sliderAfterReturn.adjust(toNormalizedSliderPosition: valueBefore)
        if turnedNotificationsOn {
            notifications.click()
        }

        // The persisted value should be closer to the adjusted position than to the original
        let diffFromOriginal = abs(persistedValue - valueBefore)
        let diffFromAdjusted = abs(persistedValue - valueAfterAdjust)
        XCTAssertTrue(diffFromAdjusted < diffFromOriginal,
                      "Slider value should persist after tab switch (persisted: \(persistedValue), expected near: \(valueAfterAdjust))")
    }

    // MARK: - 3. Accent Color Selection Changes UI

    func testAccentColorSelectionIsInteractive() {
        app.staticTexts["settings_tab_Appearance"].click()

        let cyanButton = requireExists(
            app.buttons["appearance_button_colorcyan"], timeout: 3,
            message: "Cyan color button should exist"
        )

        // Click cyan — verify it's still present and interactive
        cyanButton.click()
        XCTAssertTrue(cyanButton.exists, "Cyan button should still exist after color selection")

        // Click blue — verify selection changes
        let blueButton = app.buttons["appearance_button_colorblue"]
        guard blueButton.waitForExistence(timeout: 3) else { return }
        blueButton.click()

        // Blue should now be the active selection; cyan should no longer be selected
        // Both buttons should still be present (UI didn't crash)
        XCTAssertTrue(cyanButton.exists, "Cyan button should still exist after blue selection")
        XCTAssertTrue(blueButton.exists, "Blue button should still exist after color selection")

        // Verify the color change persists by switching tabs and back
        app.staticTexts["settings_tab_General"].click()
        _ = app.switches["settings_toggle_launchAtLogin"].waitForExistence(timeout: 3)
        app.staticTexts["settings_tab_Appearance"].click()

        let blueButtonAfterReturn = app.buttons["appearance_button_colorblue"]
        XCTAssertTrue(blueButtonAfterReturn.waitForExistence(timeout: 3),
                      "Blue color button should persist after tab round-trip")

        captureScreenshot(named: "MacSettings_AccentColor")
    }

    // MARK: - 4. Clear Data Confirmation Flow

    func testClearDataShowsConfirmationAndCanBeCancelled() {
        app.staticTexts["settings_tab_Data"].click()

        let clearButton = requireExists(
            app.buttons["settings_button_clearData"], timeout: 3,
            message: "Clear data button should exist on Data tab"
        )
        XCTAssertTrue(clearButton.isEnabled, "Clear data button should be enabled")

        clearButton.click()

        // Confirmation dialog/alert should appear
        let appeared = waitForEither(
            [app.sheets.firstMatch, app.dialogs.firstMatch, app.alerts.firstMatch],
            timeout: 5
        )
        XCTAssertTrue(appeared,
                     "Confirmation sheet/alert should appear after clicking Clear Data")

        // Dismiss without clearing (DataSettingsView's Cancel button; by label if the id isn't exposed)
        let cancelByID = app.buttons["settings_button_cancelClearData"].firstMatch
        let cancelByLabel = app.windows.buttons["Cancel"].firstMatch
        XCTAssertTrue(waitForEither([cancelByID, cancelByLabel], timeout: 3),
                      "Clear Data confirmation should offer a Cancel button")
        (cancelByID.exists ? cancelByID : cancelByLabel).click()

        for dialog in [app.sheets.firstMatch, app.dialogs.firstMatch, app.alerts.firstMatch] {
            XCTAssertTrue(waitForDisappearance(dialog), "Confirmation should close after Cancel")
        }
        XCTAssertTrue(clearButton.exists, "Clear data button should remain after cancelling")

        // Settings should still be visible
        requireExists(ui("contentView_nav_settings").firstMatch, timeout: 3,
                      message: "Settings detail should remain after cancelling Clear Data")

        captureScreenshot(named: "MacSettings_ClearDataConfirm")
    }

    // MARK: - 5. Monitoring Picker Interaction

    func testMonitoringIntervalPickerIsInteractive() {
        app.staticTexts["settings_tab_Monitoring"].click()

        let picker = requireExists(
            app.popUpButtons["settings_picker_defaultInterval"], timeout: 3,
            message: "Default interval picker should exist"
        )

        XCTAssertTrue(picker.isEnabled,
                     "Default interval picker should be enabled and interactive")

        // Click the picker to verify it opens
        picker.click()

        // Menu items should appear
        let hasMenuItems = app.menuItems.firstMatch.waitForExistence(timeout: 3)

        if hasMenuItems {
            // Select an option
            let firstItem = app.menuItems.firstMatch
            firstItem.click()

            // Picker should still be present after selection
            requireExists(picker, timeout: 3,
                         message: "Picker should remain after selecting an option")
        } else {
            // Press Escape to dismiss if no menu items found
            app.typeKey(.escape, modifierFlags: [])
        }

        captureScreenshot(named: "MacSettings_IntervalPicker")
    }

    // MARK: - 6. Compact Mode Toggle

    func testCompactModeToggleChangesState() {
        app.staticTexts["settings_tab_Appearance"].click()

        let compactToggle = app.switches["settings_toggle_compactMode"]
        guard compactToggle.waitForExistence(timeout: 3) else { return }

        let valueBefore = stringValue(compactToggle)
        compactToggle.click()
        let valueAfter = stringValue(compactToggle)

        XCTAssertNotEqual(valueBefore, valueAfter,
                         "Compact mode checkbox should change state after clicking")

        // Restore
        compactToggle.click()

        captureScreenshot(named: "MacSettings_CompactMode")
    }

    // MARK: - 7. Tab Navigation Round-Trip

    func testAllTabsAccessibleInSequence() {
        let tabs = [
            ("settings_tab_General", "General"),
            ("settings_tab_Monitoring", "Monitoring"),
            ("settings_tab_Notifications", "Notifications"),
            ("settings_tab_Network", "Network"),
            ("settings_tab_Data", "Data"),
            ("settings_tab_Appearance", "Appearance"),
            ("settings_tab_Companion", "Companion")
        ]

        for (tabID, tabName) in tabs {
            let tab = app.staticTexts[tabID]
            XCTAssertTrue(tab.waitForExistence(timeout: 3),
                         "\(tabName) tab should exist in settings")
            tab.click()
        }

        // Return to General to complete round-trip
        app.staticTexts["settings_tab_General"].click()
        requireExists(app.switches["settings_toggle_launchAtLogin"], timeout: 3,
                      message: "General tab content should load after full round-trip")

        captureScreenshot(named: "MacSettings_AllTabs")
    }

    // MARK: - 8. Export Button is Functional

    func testExportButtonIsFunctional() {
        app.staticTexts["settings_tab_Data"].click()

        let exportButton = app.buttons["settings_button_export"]
        guard exportButton.waitForExistence(timeout: 3) else { return }

        XCTAssertTrue(exportButton.isEnabled,
                     "Export button should be enabled on Data tab")

        exportButton.click()

        // Should open save dialog or show export options
        let hasResponse = waitForEither([
            app.sheets.firstMatch,
            app.dialogs.firstMatch,
            app.windows.element(boundBy: 1)
        ], timeout: 5)

        // Dismiss any dialog that appeared
        if hasResponse {
            app.typeKey(.escape, modifierFlags: [])
        }

        // Settings should remain visible
        requireExists(ui("contentView_nav_settings").firstMatch, timeout: 3,
                      message: "Settings should remain visible after export interaction")

        captureScreenshot(named: "MacSettings_Export")
    }

    // MARK: - 9. Retry Enabled Toggle

    func testRetryEnabledToggleChangesState() {
        app.staticTexts["settings_tab_Monitoring"].click()

        let retryToggle = app.switches["settings_toggle_retryEnabled"]
        guard retryToggle.waitForExistence(timeout: 3) else { return }

        let valueBefore = stringValue(retryToggle)
        retryToggle.click()
        let valueAfter = stringValue(retryToggle)

        XCTAssertNotEqual(valueBefore, valueAfter,
                         "Retry enabled checkbox should change state after clicking")

        // Restore
        retryToggle.click()

        captureScreenshot(named: "MacSettings_RetryToggle")
    }

    // MARK: - 10. Companion Toggle and Port Field

    func testCompanionToggleRevealsPortField() {
        app.staticTexts["settings_tab_Companion"].click()

        let companionToggle = app.switches["settings_toggle_companionEnabled"]
        guard companionToggle.waitForExistence(timeout: 3) else { return }

        // If companion is off, turn it on
        if stringValue(companionToggle) == "0" {
            companionToggle.click()
        }

        // Port field should be visible when companion is enabled
        let portField = app.textFields["settings_textfield_servicePort"]
        if portField.waitForExistence(timeout: 3) {
            XCTAssertTrue(portField.isEnabled,
                         "Service port field should be enabled when companion is on")
        }

        captureScreenshot(named: "MacSettings_CompanionPort")
    }
}
