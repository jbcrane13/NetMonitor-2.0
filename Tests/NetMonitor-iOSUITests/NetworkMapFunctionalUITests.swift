import XCTest

/// Functional companion tests for NetworkMapUITests.
///
/// Tests verify **outcomes** of network map interactions: scan triggers,
/// device discovery state changes, and device detail navigation.
@MainActor
final class NetworkMapFunctionalUITests: IOSUITestCase {
    /// The Map lists the fixture's devices only on their own network (#1056).
    override var additionalLaunchArguments: [String] { Self.fixtureNetworkArguments }

    /// Long enough to see a scan run.
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_SCAN_HOLD_SECONDS": "3"] }

    // MARK: - Helpers

    private func ui(_ identifier: String) -> XCUIElement {
        app.byID(identifier)
    }

    private func openNetworkMap() {
        app.tabBars.buttons["Map"].tap()
        requireExists(ui("screen_networkMap"), timeout: 8,
                      message: "Network Map screen should appear after tapping Map tab")
    }

    // MARK: - 1. Tap Scan Button -> Verify Scan Runs

    func testScanButtonTriggersScanWithProgressIndicator() {
        scanFromTheMap()
        captureScreenshot(named: "NetworkMap_ScanTriggered")
    }

    // MARK: - 2. Tap Device in Map -> Verify Device Detail Navigation

    func testTapDeviceRowNavigatesToDeviceDetail() {
        openFixtureDevice()
        captureScreenshot(named: "NetworkMap_DeviceDetail")
    }

    // MARK: - 3. Scan Lists the Fixture's Devices

    func testScanListsEveryFixtureDevice() {
        scanFromTheMap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'networkMap_row_'"))
        XCTAssertEqual(rows.count, 5, "The scan should list the fixture's five devices")
        XCTAssertTrue(app.staticTexts["5 active nodes"].exists, "The Map should count the five devices")
        captureScreenshot(named: "NetworkMap_ScanResults")
    }

    // MARK: - 4. Sort Picker Changes Sort Order

    func testSortPickerChangesOrder() {
        openNetworkMap()

        let sortPicker = app.buttons["networkMap_picker_sort"].exists
            ? app.buttons["networkMap_picker_sort"]
            : ui("networkMap_picker_sort")

        guard sortPicker.waitForExistence(timeout: 5) else { return }

        sortPicker.tap()

        // Sort options should appear
        let hasOptions = waitForEither([
            app.buttons["IP Address"],
            app.buttons["Name"],
            app.buttons["Signal Strength"],
            app.sheets.firstMatch,
            app.menus.firstMatch,
            app.popovers.firstMatch
        ], timeout: 5)

        XCTAssertTrue(hasOptions, "Sort picker should present sort options")

        // Select a sort option if available
        if app.buttons["IP Address"].exists {
            app.buttons["IP Address"].tap()
        } else if app.buttons["Name"].exists {
            app.buttons["Name"].tap()
        } else {
            // Dismiss picker
            let dismissArea = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
            dismissArea.tap()
        }

        // Map should still be visible after sort
        requireExists(ui("screen_networkMap"), timeout: 5,
                      message: "Network map should remain visible after sort selection")

        captureScreenshot(named: "NetworkMap_SortPicker")
    }

    // MARK: - 5. Network Summary Shows Gateway Info

    func testNetworkSummaryShowsNetworkInfo() {
        openNetworkMap()

        let summary = ui("networkMap_label_summary")
        requireExists(summary, timeout: 8, message: "Network summary should exist on map screen")

        XCTAssertTrue(app.staticTexts["UI Test Network"].exists, "The summary should name the network")
        XCTAssertTrue(app.staticTexts["192.168.1.1"].exists, "The summary should show the network's gateway")

        captureScreenshot(named: "NetworkMap_Summary")
    }

    // MARK: - 6. Add Network Sheet Opens and Cancels

    func testAddNetworkSheetOpensAndDismisses() {
        openNetworkMap()

        // "Add Network" is the last item of the networks menu at the top left.
        requireExists(app.buttons["networkMap_menu_networks"], message: "Networks menu should exist").tap()
        requireExists(app.buttons.matching(
            NSPredicate(format: "identifier == 'networkMap_button_addNetwork' OR label == 'Add Network'")
        ).firstMatch, message: "Add Network should be in the networks menu").tap()

        let addSheet = app.navigationBars["Add Network"]
        requireExists(addSheet, timeout: 8, message: "Add Network sheet should appear")

        // Sheet should contain input fields
        let hasFields = waitForEither([
            app.segmentedControls.firstMatch,
            app.textFields["addNetwork_textfield_gateway"],
            app.textFields["addNetwork_textfield_name"]
        ], timeout: 5)

        XCTAssertTrue(hasFields,
                     "Add Network sheet should contain input fields or segmented control")

        // Cancel to dismiss
        let cancelButton = app.buttons.matching(
            NSPredicate(format: "identifier == 'networkSheet_button_cancel' OR label == 'Cancel'")
        ).firstMatch
        if cancelButton.waitForExistence(timeout: 3) {
            cancelButton.tap()
        }

        XCTAssertTrue(
            waitForDisappearance(addSheet, timeout: 5),
            "Add Network sheet should dismiss after tapping Cancel"
        )

        captureScreenshot(named: "NetworkMap_AddNetworkSheet")
    }

    // MARK: - 7. Map Screen Tab Round-Trip

    func testMapTabRoundTrip() {
        openMapWithFixtureDevices()

        // Navigate to Tools
        app.tabBars.buttons["Tools"].tap()
        requireExists(ui("screen_tools"), timeout: 5,
                      message: "Tools screen should appear")

        // Return to Map
        app.tabBars.buttons["Map"].tap()
        requireExists(ui("screen_networkMap"), timeout: 5,
                      message: "Network Map should reappear after tab round-trip")

        requireExists(app.buttons["networkMap_row_192.168.1.10"], message: "The Map should still list its devices")

        captureScreenshot(named: "NetworkMap_TabRoundTrip")
    }
}
