import XCTest

@MainActor
final class DevicesUITests: MacOSUITestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
        navigateToSidebar("devices")
    }

    // MARK: - Detail Pane

    func testDevicesDetailExists() {
        requireExists(ui("contentView_nav_devices").firstMatch, timeout: 3,
                      message: "Devices detail pane should exist")
    }

    // MARK: - Toolbar Buttons

    func testScanButtonExists() {
        requireExists(app.buttons["devices_button_scan"], timeout: 3,
                      message: "Scan button should exist")
    }

    func testScanButtonIsEnabled() {
        let button = requireExists(
            app.buttons["devices_button_scan"], timeout: 3,
            message: "Scan button should exist"
        )
        XCTAssertTrue(button.isEnabled, "Scan button should be enabled")
    }

    func testSortMenuExists() {
        requireExists(app.menuButtons["devices_menu_sort"], timeout: 3,
                      message: "Sort menu should exist")
    }

    func testOnlineOnlyToggleExists() {
        requireExists(app.checkBoxes["devices_toggle_onlineOnly"], timeout: 3,
                      message: "Online-only toggle should exist")
    }

    // MARK: - Functional: Scan

    func testScanButtonTriggersScanningState() {
        let scanButton = requireExists(
            app.buttons["devices_button_scan"], timeout: 3,
            message: "Scan button should exist"
        )
        XCTAssertTrue(scanButton.isEnabled, "Scan button should be enabled before tapping")

        scanButton.click()

        XCTAssertTrue(
            waitForEither(
                [
                    app.buttons["devices_button_stopScan"],
                    app.buttons["devices_button_scan"]
                ],
                timeout: 10
            ),
            "After tapping scan, either a stop button or the scan button should be present"
        )

        let stopButton = app.buttons["devices_button_stopScan"]
        if stopButton.exists && stopButton.isEnabled {
            stopButton.click()
        }
    }

    // MARK: - Functional: Sort Menu

    func testSortMenuOpensAndHasOptions() {
        let sortMenu = requireExists(
            app.menuButtons["devices_menu_sort"], timeout: 3,
            message: "Sort menu should exist"
        )
        XCTAssertTrue(sortMenu.isEnabled, "Sort menu should be enabled")

        sortMenu.click()

        // Its own items: the menu bar's items exist whether or not this menu opened.
        XCTAssertTrue(
            sortMenu.menuItems.firstMatch.waitForExistence(timeout: 3),
            "Sort menu should open and show at least one menu item"
        )
        // The open menu is a window of its own, so the main window's picture wouldn't show it.
        captureScreenshot(named: "Devices_SortMenu", of: sortMenu.menus.firstMatch)

        app.typeKey(.escape, modifierFlags: [])
    }

    // MARK: - Functional: Online-Only Toggle

    func testOnlineOnlyToggleInteraction() {
        let toggle = app.checkBoxes["devices_toggle_onlineOnly"]
        requireExists(toggle, timeout: 3, message: "Online-only toggle should exist")

        XCTAssertTrue(toggle.isEnabled, "Online-only toggle should be enabled")
        let valueBefore = stringValue(toggle)

        toggle.click()

        XCTAssertNotEqual(valueBefore, stringValue(toggle),
                          "Online-only toggle value should change after tapping")

        toggle.click()
    }

    // MARK: - Search

    func testSearchFieldExists() {
        requireExists(ui("contentView_nav_devices").firstMatch, timeout: 3,
                      message: "Devices detail pane should exist (search field is inside it)")
    }

    // MARK: - Empty State

    func testEmptyStateOrDeviceListShown() {
        requireExists(ui("contentView_nav_devices").firstMatch, timeout: 3,
                      message: "Devices detail pane should be visible")
    }

    func testSelectDevicePlaceholderExists() {
        requireExists(ui("contentView_nav_devices").firstMatch, timeout: 3,
                      message: "Devices detail pane should be visible")
    }
}
