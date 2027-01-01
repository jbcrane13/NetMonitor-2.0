import XCTest

@MainActor
final class DeviceDetailUITests: IOSUITestCase {
    /// The Map lists the fixture's devices only on their own network (#1056).
    override var additionalLaunchArguments: [String] { Self.fixtureNetworkArguments }

    // MARK: - Network Map Screen

    func testNetworkMapScreenShowsContent() throws {
        navigateToMap()
        let screen = app.byID("screen_networkMap")
        XCTAssertTrue(screen.waitForExistence(timeout: 5),
                     "Network map screen should exist after tapping Map tab")
        // FUNCTIONAL: screen should contain at least a scan button
        XCTAssertTrue(
            app.buttons["networkMap_button_scan"].waitForExistence(timeout: 3),
            "Network map screen should contain a scan button"
        )
    }

    func testScanButtonIsTappable() throws {
        navigateToMap()
        let scanButton = app.buttons["networkMap_button_scan"]
        XCTAssertTrue(scanButton.waitForExistence(timeout: 5),
                     "Scan button should exist on network map")
        XCTAssertTrue(scanButton.isEnabled, "Scan button should be tappable")
    }

    // MARK: - Device Detail (uitest-device-0, opened from the Map)

    func testDeviceDetailScreenShowsDeviceInfo() throws {
        openFixtureDevice()
        for (row, value) in [("macAddress", "AA:BB:CC:DD:EE:00"), ("hostname", "uitest-device-0")] {
            requireExists(
                app.text(carrying: "deviceDetail_row_\(row)", matching: value), message: "The page should show \(value)"
            )
        }
    }

    func testDeviceDetailHeaderDisplaysIconAndName() throws {
        openFixtureDevice()
        requireExists(app.byID("deviceDetail_image_deviceType"), message: "The header should show the device's icon")
        let name = requireExists(app.byID("deviceDetail_label_displayName"), message: "The header should show the device's name")
        XCTAssertEqual(name.label, "uitest-device-0")
    }

    func testDeviceDetailNetworkInfoSectionContainsData() throws {
        openFixtureDevice()
        XCTAssertTrue(app.byID("deviceDetail_label_networkInfoTitle").exists, "The network section should have its title")
    }

    func testDeviceDetailServicesSectionExists() throws {
        openFixtureDevice()
        let title = requireExists(app.staticTexts["deviceDetail_label_servicesTitle"], message: "The page should have a services section")
        XCTAssertEqual(title.label, "Services & Ports")
    }

    /// Checks the actions without pressing them: they would reach for the device.
    func testDeviceDetailQuickActionsAreTappable() throws {
        openFixtureDevice()
        for action in ["ping", "portScan", "dnsLookup"] {
            requireTappable(app.buttons["deviceDetail_button_\(action)"])
        }
    }

    func testDeviceDetailScanPortsButtonIsEnabled() throws {
        openFixtureDevice()
        // By their own identifiers: the services card's must not replace them (#1072).
        requireTappable(app.buttons["deviceDetail_button_scanPorts"])
        requireExists(app.buttons["deviceDetail_button_discoverServices"], message: "The card should offer Discover Services")
    }

    // MARK: - Functional Tests

    func testDeviceDetailClosesBackToList() throws {
        openFixtureDevice()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(waitForDisappearance(app.byID("screen_deviceDetail"), timeout: 5), "Back should close the device's page")
        requireExists(app.buttons["networkMap_row_192.168.1.10"], message: "Back should return to the Map's devices")
    }

    // MARK: - Helpers

    private func navigateToMap() {
        requireExists(app.tabBars.buttons["Map"], message: "The Map tab should exist").tap()
    }

    /// Scrolls the button into view and checks that it could be pressed. It never presses it.
    private func requireTappable(_ button: XCUIElement, line: UInt = #line) {
        scrollToElement(button)
        XCTAssertTrue(button.exists && button.isHittable, "\(button) should be on screen", line: line)
        XCTAssertTrue(button.isEnabled, "\(button) should be enabled", line: line)
    }
}
