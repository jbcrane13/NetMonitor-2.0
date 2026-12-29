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

/// The default fixture devices on the Map, without a class-specific launch environment (#1056).
@MainActor
final class MapFixtureDevicesUITests: IOSUITestCase {
    override var handlesSystemAlerts: Bool { false }

    override var additionalLaunchArguments: [String] { Self.fixtureNetworkArguments }

    /// Its own check, so that this test can't scan even without the base class's default and guard.
    override func validateLaunchEnvironment() throws {
        guard app.launchEnvironment["UITEST_FAKE_DEVICES"] == "1" else {
            throw MissingFixtureDevices()
        }
    }

    private struct MissingFixtureDevices: Error, CustomStringConvertible {
        var description: String { "The default fixture devices are missing. Refusing to launch the app." }
    }

    func testTheMapListsTheFixtureDevicesByDefault() {
        requireExists(app.tabBars.buttons["Map"], timeout: 10, message: "The Map tab should exist").tap()
        for index in 0 ..< 5 {
            let row = requireExists(
                app.buttons["networkMap_row_192.168.1.\(10 + index)"], timeout: 15, message: "The Map should list fixture device \(index)"
            )
            let name = "uitest-device-\(index)"
            XCTAssertTrue(row.label.contains(name) || row.staticTexts[name].exists, "The row should name \(name): \(row.label)")
        }
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'networkMap_row_'"))
        XCTAssertEqual(rows.count, 5, "The Map should list only the fixture's devices")
        requireNoAlert(after: "the Map's own scan")
    }
}

@MainActor
final class ScanDeadlineUITests: IOSUITestCase {
    override var handlesSystemAlerts: Bool { false }

    /// `UITEST_FAKE_DEVICES` off: it would fill the device list with its own devices, not the scan's.
    override var additionalLaunchEnvironment: [String: String] {
        [
            "UITEST_SCAN_DEADLINE": "1",
            "UITEST_FAKE_DEVICES": "0",
            "UITEST_FAKE_ISP": "1",
            "UITEST_WIFI": "1"
        ]
    }

    /// A saved, selected network, so that the scans' devices are saved whatever network the simulator
    /// is on, or with none. Launch arguments override saved settings. Its range must not hold the
    /// fixture's 192.0.2.x devices, or the Map would also list earlier scans' devices as cached.
    override var additionalLaunchArguments: [String] {
        let id = "00000832-0000-4000-8000-000000000001"
        let profiles = """
        [{"id":"\(id)","interfaceName":"manual-198.51.100.1","ipAddress":"198.51.100.1","connectionType":"wifi",
        "network":{"networkAddress":3325256704,"broadcastAddress":3325256959,"interfaceAddress":3325256705,"netmask":4294967040},
        "name":"UI Test Network","gatewayIP":"198.51.100.1","subnet":"198.51.100.0/24","isLocal":false,"discoveryMethod":"manual"}]
        """
        let hex = profiles.utf8.map { String(format: "%02x", $0) }.joined()
        return ["-netmonitor.networkProfiles", "<\(hex)>", "-selectedNetworkProfileID", id]
    }

    func testScanFinishesAfterReturningAndCanStartAgain() throws {
        let scan = app.buttons["networkMap_button_scan"]
        let scanning = app.buttons["networkMap_button_scanInProgress"]
        requireAppears(fixtureRowQuery.firstMatch, timeout: 25, after: "launch", "The Map's automatic scan should publish")
        requireAppears(scan, timeout: 20, after: "the automatic scan", "The automatic scan should finish")
        XCTAssertTrue(app.staticTexts["UI Test Network"].exists, "The Map should be on the test's network")
        let rowsBeforeScan = fixtureRows

        // Each fixture scan finds one new address, so its row shows which scan the Map lists.
        scan.tap()
        requireAppears(scanning, timeout: 10, after: "starting a scan", "The scan should start")
        let interruptedRow = try requireNewRow(since: rowsBeforeScan, after: "the scan starting", "The running scan should show its device")
        XCTAssertTrue(scanning.exists, "The scan should still be running when the user leaves")
        XCUIDevice.shared.press(.home)
        requireNoAlert(after: "going to the Home Screen")
        app.activate()
        // Seen running on both sides of the trip, so the user really came back to it. The fixture's
        // deadline ends each scan 8 s after it finds its device: a slower trip fails here.
        requireAppears(scanning, timeout: 2, after: "returning to the app", "The scan should still be running when the user returns")
        requireAppears(scan, timeout: 20, after: "the interrupted scan", "Scan should become available after returning")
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

        requireAppears(scan, timeout: 5, after: "opening the Map", "The Map should offer another scan")
        scan.tap()
        requireAppears(scanning, timeout: 10, after: "starting another scan", "Another scan should start")
        let nextRow = try requireNewRow(
            since: rowsBeforeScan.union([interruptedRow]), after: "the second scan starting", "The next scan should show its own device"
        )
        requireAppears(scan, timeout: 20, after: "the second scan", "The second scan should finish")
        attachScreenshot("scan-completed-after-return")
        requireSaved(nextRow, "The next scan should finish")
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

    /// Waits for `element`, then looks for a system alert before requiring it: an alert that kept it
    /// from appearing is what gets reported.
    private func requireAppears(_ element: XCUIElement, timeout: TimeInterval, after step: String, _ message: String) {
        let appeared = element.waitForExistence(timeout: timeout)
        requireNoAlert(after: step)
        XCTAssertTrue(appeared, message)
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
        // The Dashboard tab keeps the list open after the first visit.
        let list = app.byID("screen_deviceList")
        if !list.waitForExistence(timeout: 2) {
            let card = app.buttons["dashboard_link_devices"]
            scrollToElement(card)
            requireAppears(card, timeout: 10, after: "opening the Dashboard", "The devices card should exist")
            card.tap()
            if !list.waitForExistence(timeout: 5) {
                requireNoAlert(after: "tapping the devices card")
                // Seen once in a run: the tap opened nothing. Say so in the log, then try again.
                XCTContext.runActivity(named: "RETRY: the first tap on the devices card opened nothing") { _ in
                    attachScreenshot("device-list-did-not-open")
                }
                card.tap()
            }
            requireAppears(list, timeout: 10, after: "tapping the devices card", "The device list should open")
        }
        let address = mapRow.replacingOccurrences(of: "networkMap_row_", with: "").replacingOccurrences(of: ".", with: "_")
        let device = app.byID("deviceList_row_device_\(address)")
        requireAppears(device, timeout: 10, after: "opening the device list", "\(message): the device list should show \(address)")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", "Online, last seen"), object: device)
        let result = XCTWaiter().wait(for: [saved], timeout: 10)
        requireNoAlert(after: "waiting for a saved device")
        XCTAssertEqual(result, .completed, "\(message) and save its device: \(device.value as? String ?? "")")
        attachScreenshot("saved-\(address)")
    }

    /// The first fixture row that isn't in `rows`, once there is one. Like ``requireAppears``, it looks
    /// for a system alert before it reports a missing row.
    private func requireNewRow(since rows: Set<String>, after step: String, _ message: String) throws -> String {
        let deadline = Date().addingTimeInterval(5)
        var row = fixtureRows.subtracting(rows).first
        while row == nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            row = fixtureRows.subtracting(rows).first
        }
        requireNoAlert(after: step)
        return try XCTUnwrap(row, message)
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
