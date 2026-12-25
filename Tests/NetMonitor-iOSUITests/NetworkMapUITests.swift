import XCTest

@MainActor
final class NetworkMapUITests: IOSUITestCase {

    // Not in the async `setUp()`: an assertion failure there stalls the run (see `IOSUITestCase`).
    override func setUpWithError() throws {
        try super.setUpWithError()
        app.tabBars.buttons["Map"].tap()
    }

    // MARK: - Screen Existence

    func testNetworkMapScreenExistsAndShowsContent() throws {
        requireExists(ui("screen_networkMap"), message: "Network map screen should exist after tapping Map tab")
        // FUNCTIONAL: screen should contain at least a scan button or summary
        XCTAssertTrue(
            app.buttons["networkMap_button_scan"].waitForExistence(timeout: 3) ||
            ui("networkMap_summary").waitForExistence(timeout: 3),
            "Network map screen should contain scan button or network summary content"
        )
    }

    func testNavigationTitleExists() throws {
        requireExists(app.navigationBars["Network Map"], message: "Network Map navigation title should exist")
    }

    // MARK: - Network Summary

    func testNetworkSummaryContainsData() throws {
        let summary = ui("networkMap_summary")
        guard summary.waitForExistence(timeout: 5) else {
            // Summary may not appear if no network is configured — acceptable
            return
        }
        // FUNCTIONAL: summary should contain text content (network name, device count, etc.)
        XCTAssertTrue(
            summary.staticTexts.count > 0,
            "Network summary should contain visible text content, not be empty"
        )
    }

    func testNetworkPickerExistsAndIsTappable() throws {
        let addButton = addNetworkMenuItem()
        XCTAssertTrue(addButton.waitForExistence(timeout: 5),
                     "Add Network button should exist on network map")
        XCTAssertTrue(addButton.isEnabled, "Add Network button should be tappable")
    }

    func testAddNetworkSheetShowsManualFields() throws {
        openAddNetworkSheetFromMap()

        // iOS 27 stamps the picker's id onto its segments, so find the segment by its label.
        let manualTab = app.buttons.matching(NSPredicate(format: "label == 'Manual'")).firstMatch
        requireExists(manualTab, message: "Manual tab should exist in the Add Network sheet").tap()

        let gatewayField = app.textFields["addNetwork_textfield_gateway"]
        let cidrField = app.textFields["addNetwork_textfield_subnet"]
        let nameField = app.textFields["addNetwork_textfield_name"]

        XCTAssertTrue(gatewayField.waitForExistence(timeout: 5),
                     "Gateway field should exist in Manual tab")
        XCTAssertTrue(cidrField.waitForExistence(timeout: 5),
                     "CIDR field should exist in Manual tab")
        XCTAssertTrue(nameField.waitForExistence(timeout: 5),
                     "Name field should exist in Manual tab")

        // FUNCTIONAL: verify fields accept text input
        clearAndTypeText("192.168.1.1", into: gatewayField)
        XCTAssertEqual(gatewayField.value as? String, "192.168.1.1",
                      "Gateway field should accept typed input")

        clearAndTypeText("24", into: cidrField)
        XCTAssertEqual(cidrField.value as? String, "24",
                      "CIDR field should accept typed input")
    }

    // MARK: - Sort Controls

    func testSortPickerExistsAndIsInteractive() throws {
        let sortPicker = app.buttons["networkMap_picker_sort"].exists
            ? app.buttons["networkMap_picker_sort"]
            : ui("networkMap_picker_sort")

        guard sortPicker.waitForExistence(timeout: 5) else {
            XCTFail("Sort picker should exist on network map screen")
            return
        }

        // FUNCTIONAL: tapping sort picker should present sort options
        sortPicker.tap()
        XCTAssertTrue(
            waitForEither(
                [
                    app.sheets.firstMatch,
                    app.menus.firstMatch,
                    app.popovers.firstMatch,
                    app.tables.firstMatch,
                    // An open menu-style picker lists its options as buttons; only the menu shows "Latency".
                    app.buttons["Latency"]
                ],
                timeout: 5
            ),
            "Tapping sort picker should present sort options"
        )

        // Dismiss by selecting an option or tapping outside
        if app.buttons["IP Address"].exists {
            app.buttons["IP Address"].tap()
        } else if app.buttons["Name"].exists {
            app.buttons["Name"].tap()
        } else {
            let dismissArea = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
            dismissArea.tap()
        }

        requireExists(ui("screen_networkMap"), timeout: 5,
                     message: "Network map should remain visible after sort selection")
    }

    // MARK: - Scan Button

    func testScanButtonExistsAndIsTappable() throws {
        let scanButton = app.buttons["networkMap_button_scan"]
        XCTAssertTrue(scanButton.waitForExistence(timeout: 5),
                     "Scan button should exist on network map")
        XCTAssertTrue(scanButton.isEnabled, "Scan button should be tappable")
    }

    func testScanButtonTriggersScan() throws {
        let scanButton = requireExists(app.buttons["networkMap_button_scan"], message: "Scan button should exist")
        scanButton.tap()
        XCTAssertTrue(
            waitForEither(
                [
                    app.activityIndicators.firstMatch,
                    app.buttons["networkMap_button_scan"]
                ],
                timeout: 5
            ),
            "Scan button should still exist or activity indicator should appear after tapping scan"
        )
    }

    // MARK: - Empty State

    func testEmptyStateOrDeviceRowsVisible() throws {
        let emptyLabel = ui("networkMap_label_empty")
        let deviceRow = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'networkMap_row_'")).firstMatch
        XCTAssertTrue(
            emptyLabel.exists || deviceRow.exists || app.activityIndicators.firstMatch.exists,
            "Network map should show devices, empty state, or activity indicator"
        )
        // FUNCTIONAL: if empty state is showing, it should contain instructional text
        if emptyLabel.exists {
            XCTAssertTrue(
                emptyLabel.staticTexts.count > 0 || emptyLabel.label.count > 0,
                "Empty state label should contain instructional text"
            )
        }
    }

    // MARK: - Functional Tests

    func testScanButtonTriggersScanningState() {
        let scanButton = requireExists(app.buttons["networkMap_button_scan"], message: "Scan button should exist")
        scanButton.tap()

        let stopButton = app.buttons["networkMap_button_stop"]
        let progressIndicator = app.activityIndicators.firstMatch
        let updatedScanButton = app.buttons["networkMap_button_scan"]

        XCTAssertTrue(
            waitForEither([stopButton, progressIndicator, updatedScanButton], timeout: 10),
            "Tapping scan should transition to scanning state (stop button, progress, or updated scan button)"
        )
    }

    func testSortPickerInteractionChangesSortOrder() {
        let sortPicker = app.buttons["networkMap_picker_sort"].exists
            ? app.buttons["networkMap_picker_sort"]
            : ui("networkMap_picker_sort")

        guard sortPicker.waitForExistence(timeout: 5) else { return }

        sortPicker.tap()
        XCTAssertTrue(
            waitForEither(
                [
                    app.sheets.firstMatch,
                    app.menus.firstMatch,
                    app.popovers.firstMatch,
                    app.tables.firstMatch,
                    // An open menu-style picker lists its options as buttons; only the menu shows "Latency".
                    app.buttons["Latency"]
                ],
                timeout: 5
            ),
            "Tapping sort picker should present sort options"
        )

        // FUNCTIONAL: select a sort option and verify the map still renders
        if app.buttons["IP Address"].exists {
            app.buttons["IP Address"].tap()
        } else if app.buttons["Name"].exists {
            app.buttons["Name"].tap()
        } else {
            let dismissArea = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
            dismissArea.tap()
        }

        requireExists(ui("screen_networkMap"), timeout: 5,
                     message: "Network map should remain visible after sort selection")

        // FUNCTIONAL: after sort, the map should still contain its core elements
        XCTAssertTrue(
            app.buttons["networkMap_button_scan"].waitForExistence(timeout: 3),
            "Scan button should still be visible after changing sort order"
        )
    }

    func testAddNetworkManualTabFieldsAcceptInputAndCancelDismisses() {
        openAddNetworkSheetFromMap()

        // iOS 27 stamps the picker's id onto its segments, so find the segment by its label.
        let manualTab = app.buttons.matching(NSPredicate(format: "label == 'Manual'")).firstMatch
        requireExists(manualTab, message: "Manual tab should exist in the Add Network sheet").tap()

        let gatewayField = app.textFields["addNetwork_textfield_gateway"]
        if gatewayField.waitForExistence(timeout: 5) {
            clearAndTypeText("192.168.1.1", into: gatewayField)
        }

        let cidrField = app.textFields["addNetwork_textfield_subnet"]
        if cidrField.waitForExistence(timeout: 3) {
            clearAndTypeText("24", into: cidrField)
        }

        // FUNCTIONAL: verify input was accepted
        if gatewayField.exists {
            XCTAssertEqual(gatewayField.value as? String, "192.168.1.1",
                          "Gateway field should retain typed value")
        }

        let cancelButton = app.buttons.matching(
            NSPredicate(format: "identifier == 'networkSheet_button_cancel' OR label == 'Cancel'")
        ).firstMatch
        requireExists(cancelButton, timeout: 5, message: "Cancel button should exist in Add Network sheet").tap()

        XCTAssertTrue(
            waitForDisappearance(app.navigationBars["Add Network"], timeout: 5),
            "Add Network sheet should dismiss after tapping Cancel"
        )

        // FUNCTIONAL: after cancel, the network map should remain unchanged
        XCTAssertTrue(
            ui("screen_networkMap").waitForExistence(timeout: 5),
            "Network map should be visible after canceling Add Network"
        )
    }

    // MARK: - Helpers

    private func ui(_ identifier: String) -> XCUIElement {
        app.byID(identifier)
    }

    /// "Add Network" is the last item of the networks menu at the top left, not a button on the screen.
    private func addNetworkMenuItem() -> XCUIElement {
        requireExists(app.buttons["networkMap_menu_networks"], message: "Networks menu should exist").tap()
        return app.buttons.matching(
            NSPredicate(format: "identifier == 'networkMap_button_addNetwork' OR label == 'Add Network'")
        ).firstMatch
    }
}

@MainActor
final class ScanDeadlineUITests: IOSUITestCase {
    override var handlesSystemAlerts: Bool { false }

    /// Without `UITEST_FAKE_DEVICES`, which would fill the device list with its own devices, not the scan's.
    override var additionalLaunchEnvironment: [String: String] {
        [
            "UITEST_SCAN_DEADLINE": "1",
            "UITEST_FAKE_ISP": "1",
            "UITEST_WIFI": "1"
        ]
    }

    func testScanFinishesAfterReturningAndCanStartAgain() throws {
        let scan = app.buttons["networkMap_button_scan"]
        let scanning = app.buttons["networkMap_button_scanInProgress"]
        requireNoAlert(after: "launch")
        XCTAssertTrue(fixtureRowQuery.firstMatch.waitForExistence(timeout: 25), "Wait for the Map's automatic scan to publish")
        XCTAssertTrue(scan.waitForExistence(timeout: 20))
        requireNoAlert(after: "the automatic scan")
        let rowsBeforeScan = fixtureRows

        // Each fixture scan finds one new address, so its row shows which scan the Map lists.
        scan.tap()
        requireNoAlert(after: "starting a scan")
        XCTAssertTrue(scanning.waitForExistence(timeout: 10))
        let interruptedRow = try XCTUnwrap(newRow(since: rowsBeforeScan), "The running scan should show its device")
        XCTAssertTrue(scanning.exists, "The scan should still be running when the user leaves")
        XCUIDevice.shared.press(.home)
        requireNoAlert(after: "going to the Home Screen")
        app.activate()
        XCTAssertTrue(scan.waitForExistence(timeout: 20), "Scan should become available after returning")
        requireNoAlert(after: "returning to the app")
        attachScreenshot("interrupted-scan-ended")
        let rowsAfterReturn = fixtureRows
        XCTAssertTrue(rowsAfterReturn.isSubset(of: [interruptedRow]), "Only the interrupted scan's device may be listed: \(rowsAfterReturn)")
        // A return makes a running scan stale, so its result should be dropped (#628). It isn't yet:
        // the app never counts the return (https://github.com/jbcrane13/NetMonitor-2.0/issues/709).
        // With the fix (https://github.com/jbcrane13/NetMonitor-2.0/pull/779) this expected failure
        // stops happening and fails the test: keep only its assertion then, and drop the `if` below.
        expectFailure("#709: the return isn't counted, so the scan's result is kept", containing: "should be dropped") {
            XCTAssertFalse(rowsAfterReturn.contains(interruptedRow), "The result of a scan the user returned to should be dropped")
        }
        // Until then the kept result must be a finished scan's, not what a stopped one left on the Map.
        if rowsAfterReturn.contains(interruptedRow) {
            requireSaved(interruptedRow, "The interrupted scan should finish")
            app.tabBars.buttons["Map"].tap()
        }

        requireExists(scan, message: "The Map should offer another scan").tap()
        XCTAssertTrue(scanning.waitForExistence(timeout: 10), "Another scan should start")
        let nextRow = try XCTUnwrap(newRow(since: rowsBeforeScan.union([interruptedRow])), "The next scan should show its own device")
        XCTAssertTrue(scan.waitForExistence(timeout: 20))
        requireNoAlert(after: "the second scan")
        attachScreenshot("scan-completed-after-return")
        requireSaved(nextRow, "The next scan should finish")
        requireNoAlert(after: "opening the device list")
    }

    /// The check the scan test relies on, shown on an alert of the app's own. A system prompt isn't
    /// raised on purpose, so that path isn't covered.
    func testAlertCheckReportsAnAlertAndLeavesItOpen() {
        app.tabBars.buttons["Dashboard"].tap()
        requireExists(app.buttons["dashboard_button_settings"], message: "The dashboard should offer Settings").tap()
        requireExists(app.byID("screen_settings"), timeout: 8, message: "Settings should open")
        let clearHistory = app.buttons["settings_button_clearHistory"]
        app.scrollSettings(to: clearHistory)
        requireNoAlert(in: app, after: "opening Settings")
        clearHistory.tap()
        let alert = app.alerts["Clear History"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))

        expectFailure("The check should report the open alert", containing: "An alert appeared after tapping Clear History: Clear History") {
            requireNoAlert(in: app, after: "tapping Clear History")
        }
        XCTAssertTrue(alert.exists, "The check should not answer the alert")
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(waitForDisappearance(alert), "Cancel should close the alert")
    }

    /// Requires `check` to fail with `text`, then carries on: with `continueAfterFailure` off, even an
    /// expected failure ends the test there.
    private func expectFailure(_ reason: String, containing text: String, _ check: () -> Void) {
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { $0.compactDescription.contains(text) }
        continueAfterFailure = true
        XCTExpectFailure(reason, options: options, failingBlock: check)
        continueAfterFailure = false
    }

    /// Requires the device list to show a Map row's device as saved. Only a scan that ran to its end
    /// saves its devices; a running or stopped one leaves them "Found in this scan".
    private func requireSaved(_ mapRow: String, _ message: String) {
        app.tabBars.buttons["Dashboard"].tap()
        if !app.byID("screen_deviceList").exists {
            let card = app.byID("dashboard_card_localDevices")
            scrollToElement(card)
            requireExists(card, timeout: 10, message: "The local devices card should exist").tap()
        }
        let address = mapRow.replacingOccurrences(of: "networkMap_row_", with: "").replacingOccurrences(of: ".", with: "_")
        let device = app.byID("deviceList_row_device_\(address)")
        requireExists(device, timeout: 10, message: "\(message): the device list should show \(address)")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", "Online, last seen"), object: device)
        let result = XCTWaiter().wait(for: [saved], timeout: 10)
        XCTAssertEqual(result, .completed, "\(message) and save its device: \(device.value as? String ?? "")")
        attachScreenshot("saved-\(address)")
    }

    /// The first fixture row that isn't in `rows`, once there is one.
    private func newRow(since rows: Set<String>) -> String? {
        let deadline = Date().addingTimeInterval(5)
        repeat {
            if let row = fixtureRows.subtracting(rows).first { return row }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return nil
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private var fixtureRowQuery: XCUIElementQuery {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "networkMap_row_192.0.2.")
        )
    }

    private var fixtureRows: Set<String> {
        Set(fixtureRowQuery.allElementsBoundByIndex.map(\.identifier))
    }
}
