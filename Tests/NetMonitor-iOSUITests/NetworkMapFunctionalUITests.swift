import XCTest

/// Functional companion tests for NetworkMapUITests.
///
/// Tests verify **outcomes** of network map interactions: scan triggers,
/// device discovery state changes, and device detail navigation.
@MainActor
final class NetworkMapFunctionalUITests: IOSUITestCase {
    /// The Map lists the fixture's devices only on their own network (#1056).
    override var additionalLaunchArguments: [String] { Self.fixtureNetworkArguments }

    override var additionalLaunchEnvironment: [String: String] { Self.datedScans }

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

    // MARK: - 5. Network Summary Shows Gateway Info

    func testNetworkSummaryShowsNetworkInfo() {
        openNetworkMap()

        let summary = ui("networkMap_label_summary")
        requireExists(summary, timeout: 8, message: "Network summary should exist on map screen")

        XCTAssertTrue(app.staticTexts["UI Test Network"].exists, "The summary should name the network")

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

// MARK: - Sorting the Map

@MainActor
final class NetworkMapSortUITests: IOSUITestCase {
    override var additionalLaunchArguments: [String] { Self.fixtureNetworkArguments }

    /// "office-laser" (.30) is the sixth device: last by address, first by name. The five others sort
    /// the same both ways.
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_RULE_SCAN_DEVICES": "1"] }

    func testSortingByNameReordersTheRows() {
        openMapWithFixtureDevices()
        requireExists(app.buttons["networkMap_row_192.168.1.30"], message: "The Map should list office-laser")
        XCTAssertEqual(rowOrder, ["10", "11", "12", "13", "14", "30"], "The Map starts sorted by address")

        let sortPicker = app.byID("networkMap_picker_sort")
        requireExists(sortPicker, message: "The Map should have its sort picker").tap()
        // A tap while the menu animates in can be lost.
        let name = app.buttons["Name"]
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: name)
        XCTAssertEqual(XCTWaiter().wait(for: [hittable], timeout: 5), .completed, "The picker should offer Name")
        name.tap()

        let byName = ["30", "10", "11", "12", "13", "14"]
        let deadline = Date().addingTimeInterval(5)
        while rowOrder != byName, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTAssertEqual(rowOrder, byName, "Sorting by name should put office-laser first")
        captureScreenshot(named: "NetworkMap_SortedByName")
    }

    /// The last part of each row's address, top to bottom.
    private var rowOrder: [String] {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'networkMap_row_'")).allElementsBoundByIndex
            .sorted { $0.frame.minY < $1.frame.minY }
            .map { $0.identifier.replacingOccurrences(of: "networkMap_row_192.168.1.", with: "") }
    }
}
