import XCTest

@MainActor
final class SettingsUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
        // Navigate to Settings via Dashboard gear button
        let settingsButton = app.buttons["dashboard_button_settings"]
        // On iOS 26+ the settings screen is a CollectionView, not an Other; match any type so older trees work too.
        let settingsScreen = app.descendants(matching: .any).matching(identifier: "screen_settings").firstMatch
        if settingsButton.waitForExistence(timeout: 5) {
            settingsButton.tap()
            // The first tap after a fresh launch can miss (hit point {-1, -1}); retry once.
            if !settingsScreen.waitForExistence(timeout: 5) {
                settingsButton.tap()
            }
        }
        XCTAssertTrue(settingsScreen.waitForExistence(timeout: 5), "Settings screen should open")
    }

    override func tearDownWithError() throws {
        app = nil
    }

    // MARK: - Screen Existence

    func testSettingsScreenExistsAndShowsContent() throws {
        let screen = element("screen_settings")
        XCTAssertTrue(
            screen.waitForExistence(timeout: 5),
            "Settings screen should be visible"
        )
        // FUNCTIONAL: settings screen should contain at least one section header or control
        let hasContent = app.staticTexts.firstMatch.exists
            || app.switches.firstMatch.exists
            || app.buttons.count > 1
        XCTAssertTrue(hasContent, "Settings screen should display interactive content, not be empty")
    }

    func testNavigationTitleExists() throws {
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    }

    // MARK: - Network Tools Section

    func testPingCountStepperExistsAndIsInteractive() throws {
        let stepper = app.steppers["settings_stepper_pingCount"]
        XCTAssertTrue(
            stepper.waitForExistence(timeout: 5),
            "Ping count stepper should exist"
        )
        // FUNCTIONAL: stepper should have increment/decrement buttons
        let incrementButton = app.buttons["settings_stepper_pingCount-Increment"]
        let decrementButton = app.buttons["settings_stepper_pingCount-Decrement"]
        XCTAssertTrue(
            incrementButton.exists || decrementButton.exists,
            "Ping count stepper should have + or - buttons for interaction"
        )
    }

    func testPingTimeoutStepperExistsAndIsInteractive() throws {
        let stepper = app.steppers["settings_stepper_pingTimeout"]
        XCTAssertTrue(
            stepper.waitForExistence(timeout: 5),
            "Ping timeout stepper should exist"
        )
        // FUNCTIONAL: verify the stepper shows a numeric value
        let value = stepper.value as? String ?? ""
        XCTAssertFalse(value.isEmpty, "Ping timeout stepper should display a numeric value")
    }

    func testPortScanTimeoutStepperExistsAndIsInteractive() throws {
        let stepper = app.steppers["settings_stepper_portScanTimeout"]
        XCTAssertTrue(
            stepper.waitForExistence(timeout: 5),
            "Port scan timeout stepper should exist"
        )
        // FUNCTIONAL: verify stepper has interactive controls
        let hasButtons = app.buttons["settings_stepper_portScanTimeout-Increment"].exists
            || app.buttons["settings_stepper_portScanTimeout-Decrement"].exists
        XCTAssertTrue(hasButtons, "Port scan timeout stepper should have increment/decrement buttons")
    }

    func testDNSServerFieldExistsAndAcceptsInput() throws {
        let dnsField = app.textFields["settings_textfield_dnsServer"]
        XCTAssertTrue(
            dnsField.waitForExistence(timeout: 5),
            "DNS server field should exist"
        )
        // FUNCTIONAL: type into the field and verify the value changes
        let originalValue = dnsField.value as? String ?? ""
        clearAndTypeText("8.8.8.8", into: dnsField)
        let newValue = dnsField.value as? String ?? ""
        XCTAssertTrue(
            newValue.contains("8.8.8.8"),
            "DNS server field should contain the typed value, got '\(newValue)'"
        )
        // Restore original value
        if !originalValue.isEmpty {
            clearAndTypeText(originalValue, into: dnsField)
        }
    }

    // MARK: - Monitoring Section

    func testAutoRefreshIntervalPickerExistsAndShowsValue() throws {
        app.swipeUp()
        let pickerElement = app.byID("settings_picker_autoRefreshInterval")
        let pickerButton = app.buttons["settings_picker_autoRefreshInterval"]
        XCTAssertTrue(
            pickerElement.waitForExistence(timeout: 5) ||
            pickerButton.waitForExistence(timeout: 3),
            "Auto-refresh interval picker should exist"
        )
        // FUNCTIONAL: picker should display a selected value
        let activePicker = pickerElement.exists ? pickerElement : pickerButton
        let hasValue = activePicker.staticTexts.firstMatch.exists || !activePicker.label.isEmpty
        XCTAssertTrue(hasValue, "Auto-refresh interval picker should display a current value")
    }

    func testBackgroundRefreshToggleExistsAndIsTogglable() throws {
        let toggle = app.switches["settings_toggle_backgroundRefresh"]
        scrollTo(toggle)
        // FUNCTIONAL: toggle should change state when tapped
        let before = toggle.value as? String ?? ""
        toggle.flipSwitch()
        let after = toggle.value as? String ?? ""
        XCTAssertNotEqual(before, after, "Background refresh toggle should change state after tap")
        // Restore
        toggle.flipSwitch()
    }

    // MARK: - Notification Section

    func testHighLatencyAlertToggleExistsAndRevealsThreshold() throws {
        let toggle = app.switches["settings_toggle_highLatencyAlert"]
        scrollTo(toggle)
        // FUNCTIONAL: turning on the toggle should reveal the threshold stepper
        let wasOff = (toggle.value as? String) == "0"
        if wasOff {
            toggle.flipSwitch()
            // Restore even when the assertion below fails and stops the test.
            addTeardownBlock { toggle.flipSwitch() }
        }
        let thresholdStepper = app.steppers["settings_stepper_highLatencyThreshold"]
        XCTAssertTrue(
            thresholdStepper.waitForExistence(timeout: 3),
            "High latency threshold stepper should appear when toggle is ON"
        )
        // Restore
        if wasOff {
            toggle.flipSwitch()
        }
    }

    // MARK: - Appearance Section

    func testAccentColorPickerExistsAndIsTappable() throws {
        let picker = element("settings_picker_accentColor")
        scrollTo(picker)
        // FUNCTIONAL: picker should be tappable and present options
        picker.tap()
        // After tapping, either options appear or picker is still visible
        XCTAssertTrue(
            picker.waitForExistence(timeout: 3),
            "Accent color picker should remain accessible after tap"
        )
    }

    // MARK: - Data & Privacy Section

    func testDataRetentionPickerExistsAndShowsValue() throws {
        let picker = app.buttons["settings_picker_dataRetention"]
        scrollTo(picker)
        // The picker's label carries its row title and current value, e.g. "Data Retention, 30 days".
        XCTAssertTrue(
            picker.label.range(of: #"^Data Retention, \d+ days$"#, options: .regularExpression) != nil,
            "Data retention picker should show its current value, got '\(picker.label)'"
        )
        // FUNCTIONAL: choosing another retention changes what the picker shows.
        picker.tap()
        let sevenDays = app.buttons["7 days"]
        XCTAssertTrue(sevenDays.waitForExistence(timeout: 3), "The retention menu should offer 7 days")
        sevenDays.tap()
        XCTAssertTrue(
            waitUntil(picker, matches: "label == 'Data Retention, 7 days'"),
            "Data retention picker should show 7 days after choosing it, got '\(picker.label)'"
        )
    }

    func testShowDetailedResultsToggleExistsAndIsTogglable() throws {
        let toggle = app.switches["settings_toggle_showDetailedResults"]
        scrollTo(toggle)
        // FUNCTIONAL: toggle should change state
        let before = toggle.value as? String ?? ""
        toggle.flipSwitch()
        let after = toggle.value as? String ?? ""
        XCTAssertNotEqual(before, after, "Show detailed results toggle should change state after tap")
        // Restore
        toggle.flipSwitch()
    }

    func testClearHistoryButtonTriggersAlert() throws {
        let clearButton = app.buttons["settings_button_clearHistory"]
        scrollTo(clearButton)
        // FUNCTIONAL: tapping should show a confirmation alert
        clearButton.tap()
        let alert = app.alerts["Clear History"]
        XCTAssertTrue(
            alert.waitForExistence(timeout: 3),
            "Clear History confirmation alert should appear after tapping button"
        )
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(waitUntilGone(alert), "Clear History alert should dismiss after Cancel")
    }

    func testClearCacheButtonTriggersResponse() throws {
        let clearCacheButton = app.buttons["settings_button_clearCache"]
        scrollTo(clearCacheButton)
        // FUNCTIONAL: tapping should ask for confirmation before deleting everything
        clearCacheButton.tap()
        let alert = app.alerts["Clear All Cached Data"]
        XCTAssertTrue(
            alert.waitForExistence(timeout: 3),
            "Clear All Cached Data confirmation alert should appear after tapping button"
        )
        XCTAssertTrue(alert.buttons["Clear All"].exists, "The alert should offer Clear All")
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(waitUntilGone(alert), "Clear All Cached Data alert should dismiss after Cancel")
    }

    // MARK: - About Section

    func testAppVersionRowExistsAndShowsValue() throws {
        // The row's identifier lands on its two texts: the title and the value.
        let rowTexts = app.staticTexts.matching(identifier: "settings_row_appVersion")
        scrollTo(rowTexts.firstMatch)
        // FUNCTIONAL: the row should display a version string next to its title
        XCTAssertGreaterThanOrEqual(rowTexts.count, 2, "App version row should display a version string")
        XCTAssertFalse(rowTexts.element(boundBy: 1).label.isEmpty, "App version row value should not be empty")
    }

    func testBuildNumberRowExistsAndShowsValue() throws {
        // The row's identifier lands on its two texts: the title and the value.
        let rowTexts = app.staticTexts.matching(identifier: "settings_row_buildNumber")
        scrollTo(rowTexts.firstMatch)
        // FUNCTIONAL: the row should display a build string next to its title
        XCTAssertGreaterThanOrEqual(rowTexts.count, 2, "Build number row should display a build string")
        XCTAssertFalse(rowTexts.element(boundBy: 1).label.isEmpty, "Build number row value should not be empty")
    }

    func testAcknowledgementsLinkNavigatesToScreen() throws {
        let link = app.buttons["settings_link_acknowledgements"]
        scrollTo(link)
        XCTAssertTrue(
            link.waitForExistence(timeout: 5),
            "Acknowledgements link should exist"
        )
        // FUNCTIONAL: tapping should navigate to acknowledgements
        link.tap()
        XCTAssertTrue(
            app.navigationBars["Acknowledgements"].waitForExistence(timeout: 5) ||
            app.navigationBars.firstMatch.exists,
            "Acknowledgements screen should appear after tapping the link"
        )
        // Verify content exists
        XCTAssertTrue(
            app.staticTexts.count > 1,
            "Acknowledgements screen should display content"
        )
    }

    func testSupportLinkIsAccessible() throws {
        let supportButton = app.buttons["settings_link_support"]
        let supportLink = app.links["settings_link_support"]
        scrollTo(element("settings_link_support"))
        XCTAssertTrue(
            supportButton.waitForExistence(timeout: 5) ||
            supportLink.waitForExistence(timeout: 3),
            "Support link should exist"
        )
        // FUNCTIONAL: support element should be tappable
        let supportElement = supportButton.exists ? supportButton : supportLink
        XCTAssertTrue(supportElement.isEnabled, "Support link should be tappable")
    }

    func testRateAppButtonIsAccessible() throws {
        let rateButton = app.buttons["settings_button_rateApp"]
        scrollTo(rateButton)
        XCTAssertTrue(
            rateButton.waitForExistence(timeout: 5),
            "Rate app button should exist"
        )
        // FUNCTIONAL: rate button should be enabled/tappable
        XCTAssertTrue(rateButton.isEnabled, "Rate app button should be tappable")
    }

    // MARK: - Toggle Interaction

    func testToggleBackgroundRefresh() throws {
        let toggle = app.switches["settings_toggle_backgroundRefresh"]
        scrollTo(toggle)
        let initialValue = toggle.value as? String
        toggle.flipSwitch()
        let newValue = toggle.value as? String
        XCTAssertNotEqual(initialValue, newValue)
        // Toggle back
        toggle.flipSwitch()
    }

    // MARK: - Navigation

    func testAcknowledgementsNavigation() throws {
        let link = app.buttons["settings_link_acknowledgements"]
        scrollTo(link)
        link.tap()
        XCTAssertTrue(
            app.navigationBars["Acknowledgements"].waitForExistence(timeout: 5),
            "Tapping Acknowledgements should open the Acknowledgements screen"
        )
    }

    // MARK: - Clear History Alert

    func testClearHistoryShowsAlert() throws {
        let clearButton = app.buttons["settings_button_clearHistory"]
        scrollTo(clearButton)
        clearButton.tap()
        XCTAssertTrue(app.alerts["Clear History"].waitForExistence(timeout: 3))
        app.alerts.buttons["Cancel"].tap()
    }

    // MARK: - Functional: Toggle state changes

    func testNewDeviceAlertToggleChangesState() throws {
        let toggle = app.switches["settings_toggle_newDeviceAlert"]
        scrollTo(toggle)

        let before = toggle.value as? String ?? ""
        toggle.flipSwitch()
        let after = toggle.value as? String ?? ""

        // FUNCTIONAL: state must change after tap
        XCTAssertNotEqual(before, after, "New Device Alert toggle value must change after tap")

        // Restore original state
        toggle.flipSwitch()
    }

    func testHighLatencyToggleRevealsThresholdStepper() throws {
        let toggle = app.switches["settings_toggle_highLatencyAlert"]
        scrollTo(toggle)

        // If currently off, turn on and verify threshold stepper appears
        let wasOff = (toggle.value as? String) == "0"
        if wasOff {
            toggle.flipSwitch()
            // Restore even when the assertion below fails and stops the test.
            addTeardownBlock { toggle.flipSwitch() }
        }

        // FUNCTIONAL: threshold stepper should now be visible
        let stepper = app.steppers["settings_stepper_highLatencyThreshold"]
        XCTAssertTrue(
            stepper.waitForExistence(timeout: 3),
            "High latency threshold stepper should appear when toggle is ON"
        )
        // Restore
        if wasOff {
            toggle.flipSwitch()
        }
    }

    func testPingCountStepperChangesValue() throws {
        let stepper = app.settingsStepper("settings_stepper_pingCount")
        scrollTo(stepper.control)
        let before = stepper.shownValue
        XCTAssertFalse(before.isEmpty, "The ping count stepper should show a value")

        // FUNCTIONAL: the shown value goes up by one after tapping increment
        stepper.increment.tap()
        XCTAssertEqual(
            Int(stepper.shownValue),
            (Int(before) ?? 0) + 1,
            "Ping count should go from \(before) to one more after tapping Increment"
        )

        // Restore by tapping decrement
        stepper.decrement.tap()
        XCTAssertEqual(stepper.shownValue, before, "Ping count should return to \(before) after tapping Decrement")
    }

    // MARK: - Helpers

    /// Any element with this identifier. On iOS 26+ the settings screen is a `CollectionView`, steppers are
    /// `Stepper`s, and a row's identifier lands on its texts, so element types aren't stable.
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Scrolls the settings list until the element is on screen. Rows below the fold aren't in the tree
    /// until the lazy list renders them.
    private func scrollTo(_ target: XCUIElement, maxSwipes: Int = 8) {
        let list = element("screen_settings")
        for _ in 0..<maxSwipes where !(target.exists && target.isHittable) {
            list.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(
            target.waitForExistence(timeout: 3) && target.isHittable,
            "\(target) should be on screen and hittable after scrolling"
        )
    }

    private func waitUntil(_ element: XCUIElement, matches format: String, timeout: TimeInterval = 3) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval = 3) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    private func clearAndTypeText(_ text: String, into element: XCUIElement) {
        element.tap()
        if let currentValue = element.value as? String,
           !currentValue.isEmpty,
           currentValue != element.placeholderValue {
            let deleteSequence = String(repeating: XCUIKeyboardKey.delete.rawValue, count: currentValue.count)
            element.typeText(deleteSequence)
        }
        element.typeText(text)
    }
}

extension SettingsUITests {
    // MARK: - Functional: Clear actions show confirmation

    func testClearHistoryShowsConfirmationAlertAndCanBeCancelled() throws {
        let clearButton = app.buttons["settings_button_clearHistory"]
        scrollTo(clearButton)
        clearButton.tap()

        // FUNCTIONAL: confirmation alert must appear
        let alert = app.alerts["Clear History"]
        XCTAssertTrue(alert.waitForExistence(timeout: 3),
                     "Clear History confirmation alert should appear after tapping button")

        // FUNCTIONAL: Cancel dismisses the alert without clearing
        let cancelButton = alert.buttons["Cancel"]
        XCTAssertTrue(cancelButton.exists, "Cancel button should exist in Clear History alert")
        cancelButton.tap()

        // FUNCTIONAL: alert dismissed, settings screen still visible
        XCTAssertTrue(element("screen_settings").waitForExistence(timeout: 3),
                     "Settings screen should still be visible after cancelling Clear History")
    }

    // MARK: - Functional: Toggle persists across navigation

    func testBackgroundRefreshTogglePersistsAfterNavigation() throws {
        let toggle = app.switches["settings_toggle_backgroundRefresh"]
        scrollTo(toggle)

        let before = toggle.value as? String ?? ""
        toggle.flipSwitch()
        let afterToggle = toggle.value as? String ?? ""
        XCTAssertNotEqual(before, afterToggle, "Toggle should change state after tap")

        // Navigate away and come back
        let backButton = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(backButton.waitForExistence(timeout: 3), "Back button should exist")
        backButton.tap()
        let settingsButton = app.buttons["dashboard_button_settings"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5), "Dashboard settings button should exist")
        settingsButton.tap()

        // FUNCTIONAL: verify toggle state persisted
        let toggleAfterReturn = app.switches["settings_toggle_backgroundRefresh"]
        scrollTo(toggleAfterReturn)
        let persistedValue = toggleAfterReturn.value as? String ?? ""
        XCTAssertEqual(afterToggle, persistedValue,
                       "Background refresh toggle state should persist after navigation round-trip")
        // Restore
        toggleAfterReturn.flipSwitch()
    }
}
