import XCTest

/// Functional companion tests for DashboardUITests.
///
/// Every test verifies an **outcome** — navigation, state change, or data display —
/// rather than mere element existence. Existing tests in DashboardUITests are
/// NOT modified; these are additive.
@MainActor
final class DashboardFunctionalUITests: IOSUITestCase {

    // MARK: - Helpers

    private func ui(_ identifier: String) -> XCUIElement {
        app.byID(identifier)
    }

    private func screenContainsText(_ substring: String) -> Bool {
        app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS[c] %@", substring)
        ).firstMatch.waitForExistence(timeout: 3)
    }

    // MARK: - 1. Health Score Card Content

    // The health score and WAN cards aren't links: the app has no health or WAN detail screen, so these
    // check what the cards show. (They used to tap and accept "navigated, or the card is still there".)
    // iOS 27 stamps a card's identifier onto its texts; `text(carrying:matching:)` reads them.
    func testHealthScoreCardShowsScoreAndGrade() {
        requireExists(ui("dashboard_card_healthScore"), timeout: 10, message: "Health score card should be visible on dashboard")
        // Until the first score the card shows "0" and "—"; then a score and its grade (A/B/C/D/F).
        requireExists(
            app.text(carrying: "dashboard_card_healthScore", matching: "^[A-F]$"),
            timeout: 20,
            message: "Health score card should show a letter grade"
        )
        XCTAssertTrue(
            app.text(carrying: "dashboard_card_healthScore", matching: "^[0-9]{1,3}$").exists,
            "Health score card should show a numeric score"
        )

        captureScreenshot(named: "Dashboard_HealthScoreCard")
    }

    // MARK: - 3. Local Devices Card -> Device List Navigation

    func testTapLocalDevicesCardNavigatesToDeviceList() {
        // The card's link button; its texts carry `dashboard_card_localDevices`.
        let devicesCard = app.buttons["dashboard_link_devices"]
        requireExists(devicesCard, timeout: 10, message: "Local devices card should exist on dashboard")

        devicesCard.tap()

        // Must navigate to device list screen
        let deviceList = ui("screen_deviceList")
        requireExists(deviceList, timeout: 8,
                      message: "Tapping local devices card should navigate to device list screen")

        // Verify functional content: device list should show network badge or device rows
        let hasContent = waitForEither([
            ui("deviceList_label_network"),
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS[c] '192.168'")
            ).firstMatch,
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS[c] 'No devices'")
            ).firstMatch
        ], timeout: 8)

        XCTAssertTrue(hasContent, "Device list should show network badge, device IPs, or empty state")

        captureScreenshot(named: "Dashboard_DeviceListNav")
    }

    // MARK: - 4. Speed Test Card -> Speed Test Tool Navigation

    func testTapSpeedTestCardNavigatesToSpeedTestTool() {
        let speedCard = app.buttons["dashboard_link_speedTest"]
        requireExists(speedCard, timeout: 10, message: "Speed test card should exist on dashboard").tap()

        // Should navigate to speed test tool screen
        let navigated = waitForEither([
            ui("screen_speedTestTool"),
            app.navigationBars["Speed Test"],
            app.buttons["speedTest_button_run"]
        ], timeout: 8)

        XCTAssertTrue(
            navigated,
            "Tapping speed test card should navigate to speed test tool screen"
        )

        captureScreenshot(named: "Dashboard_SpeedTestNav")
    }

    // MARK: - 5. Pull to Refresh -> Dashboard Reloads

    func testPullToRefreshReloadsDashboard() {
        let dashboard = ui("screen_dashboard")
        requireExists(dashboard, timeout: 10, message: "Dashboard should be visible before pull-to-refresh")

        // Record what we see before refresh
        let healthCardBefore = ui("dashboard_card_healthScore").exists

        // Perform pull-to-refresh gesture
        let start = dashboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let end = dashboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        start.press(forDuration: 0.1, thenDragTo: end)

        // After refresh, dashboard should still be visible and functional
        requireExists(dashboard, timeout: 8,
                      message: "Dashboard should remain visible after pull-to-refresh")

        // Verify the dashboard still shows content (not blank/crashed)
        let hasContent = waitForEither([
            ui("dashboard_card_healthScore"),
            ui("dashboard_label_connectionStatus"),
            ui("dashboard_card_connectivity")
        ], timeout: 8)

        XCTAssertTrue(hasContent, "Dashboard should show cards after pull-to-refresh (not blank)")

        // If health card existed before, it should still exist
        if healthCardBefore {
            XCTAssertTrue(
                ui("dashboard_card_healthScore").waitForExistence(timeout: 5),
                "Health score card should persist after refresh"
            )
        }

        captureScreenshot(named: "Dashboard_PullToRefresh")
    }

    // MARK: - 6. Settings Gear -> Settings Screen

    func testTapSettingsGearNavigatesToSettings() {
        let settingsButton = app.buttons["dashboard_button_settings"]
        requireExists(settingsButton, timeout: 5, message: "Settings gear button should exist on dashboard")

        settingsButton.tap()

        // Verify settings screen appears with actual settings content
        let settingsScreen = ui("screen_settings")
        requireExists(settingsScreen, timeout: 8,
                      message: "Settings screen should appear after tapping gear button")

        // Functional: verify settings has real content (not just empty screen)
        let hasSettingsContent = waitForEither([
            app.switches["settings_toggle_backgroundRefresh"],
            ui("settings_stepper_pingCount"),
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS[c] 'Network Tools'")
            ).firstMatch,
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS[c] 'Settings'")
            ).firstMatch
        ], timeout: 5)

        XCTAssertTrue(hasSettingsContent,
                      "Settings screen should display settings controls, not an empty screen")

        captureScreenshot(named: "Dashboard_SettingsNav")
    }

    // MARK: - 7. Dashboard Tab Bar Navigation Round-Trip

    func testDashboardTabNavigationRoundTrip() {
        // Start on dashboard
        requireExists(ui("screen_dashboard"), timeout: 5, message: "Should start on dashboard")

        // Navigate away to Map
        app.tabBars.buttons["Map"].tap()
        requireExists(ui("screen_networkMap"), timeout: 8,
                      message: "Map screen should appear after tapping Map tab")

        // Navigate back to Dashboard
        app.tabBars.buttons["Dashboard"].tap()
        requireExists(ui("screen_dashboard"), timeout: 8,
                      message: "Dashboard should reappear after tapping Dashboard tab")

        // Verify dashboard still has its cards
        let hasCards = waitForEither([
            ui("dashboard_card_healthScore"),
            ui("dashboard_label_connectionStatus")
        ], timeout: 5)

        XCTAssertTrue(hasCards, "Dashboard should retain its cards after tab round-trip")
    }

    // MARK: - 8. Connection Status Header Shows Real Status

    func testConnectionStatusHeaderShowsStatus() {
        let header = ui("dashboard_label_connectionStatus")
        requireExists(header, timeout: 10, message: "Connection status header should be visible")

        // The badge's label is its word (#722), whether or not the word is drawn.
        XCTAssertTrue(Self.monitoringBadgeWords.contains(header.label),
                      "Connection status header should show one of \(Self.monitoringBadgeWords), got: '\(header.label)'")

        captureScreenshot(named: "Dashboard_ConnectionStatus")
    }

    // MARK: - 10. Add Network Sheet Validates Input

    /// The dashboard has no Add Network entry; the sheet opens from the Map's networks menu.
    func testAddNetworkSheetValidatesGatewayInput() {
        openAddNetworkSheetFromMap()
        let sheet = app.navigationBars["Add Network"]

        // iOS 27 stamps the picker's id onto its segments, so find the segment by its label.
        requireExists(
            app.buttons.matching(NSPredicate(format: "label == 'Manual'")).firstMatch,
            message: "Manual tab should exist in the Add Network sheet"
        ).tap()

        // Validate & Add needs both the gateway and the subnet. The sheet may prefill both from the
        // current gateway, so empty them first.
        let gateway = app.textFields["addNetwork_textfield_gateway"]
        let subnet = app.textFields["addNetwork_textfield_subnet"]
        clearAndTypeText("", into: gateway)
        clearAndTypeText("", into: subnet)
        let addButton = requireExists(app.buttons["networkSheet_button_addManual"], message: "Validate & Add should exist")
        XCTAssertFalse(addButton.isEnabled, "Validate & Add should be disabled with empty fields")
        clearAndTypeText("192.168.1.1", into: gateway)
        XCTAssertFalse(addButton.isEnabled, "Validate & Add should stay disabled without a subnet")
        clearAndTypeText("192.168.1.0/24", into: subnet)
        XCTAssertTrue(addButton.isEnabled, "Validate & Add should enable once gateway and subnet are entered")

        requireExists(app.buttons["networkSheet_button_cancel"], message: "Cancel should exist").tap()
        XCTAssertTrue(waitForDisappearance(sheet, timeout: 5), "Cancel should dismiss the Add Network sheet")
    }
}

/// The default fixture ISP on Dashboard, without a class-specific launch override.
@MainActor
final class DashboardWANCardUITests: IOSUITestCase {
    override var handlesSystemAlerts: Bool { false }

    override func validateLaunchEnvironment() throws {
        guard app.launchEnvironment["UITEST_FAKE_ISP"] == "1" else {
            throw MissingISPFixture()
        }
    }

    private struct MissingISPFixture: Error, CustomStringConvertible {
        var description: String { "The default ISP fixture is missing. Refusing to launch the app." }
    }

    func testWANCardShowsFixtureISPAndPublicIPAndADNSValue() throws {
        requireExists(app.byID("dashboard_card_wan"), timeout: 10, message: "WAN card should be visible on dashboard")
        // The card's texts carry its id.
        let isp = requireExists(
            app.text(carrying: "dashboard_card_wan", matching: "^Example Test ISP$"),
            timeout: 10,
            message: "WAN card should show the default fixture ISP"
        )
        let publicIP = requireExists(
            app.text(carrying: "dashboard_card_wan", matching: "^203\\.0\\.113\\.7$"),
            message: "WAN card should show the fixture public IP"
        )

        // DNS comes from the system resolver (no fixture): "Auto" with no servers, else up to two addresses.
        let texts = app.texts(carrying: "dashboard_card_wan").allElementsBoundByIndex.map(\.label)
        let dns = texts.firstIndex(of: "DNS").flatMap { $0 + 1 < texts.count ? texts[$0 + 1] : nil } ?? ""
        let address = "^[0-9A-Fa-f:.]*[0-9][0-9A-Fa-f:.]*$"
        let servers = dns.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertTrue(
            dns == "Auto" || (!servers.isEmpty && servers.allSatisfy { $0.range(of: address, options: .regularExpression) != nil }),
            "The DNS value should be \"Auto\" or a list of addresses"
        )

        // Keep only the synthetic values, above the DNS row.
        let bounds = try XCTUnwrap(revealFixtureValues(isp, publicIP), "Both fixture values must be fully visible")
        let screenshot = app.screenshot().image
        let pixels = bounds.applying(CGAffineTransform(scaleX: screenshot.scale, y: screenshot.scale))
        let cropped = try XCTUnwrap(screenshot.cgImage?.cropping(to: pixels), "Crop the two fixture values")
        let attachment = XCTAttachment(image: UIImage(cgImage: cropped))
        attachment.name = "1026-default-isp"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func revealFixtureValues(_ isp: XCUIElement, _ publicIP: XCUIElement) -> CGRect? {
        let dashboard = app.scrollViews.matching(identifier: "screen_dashboard").firstMatch
        let navigationBar = app.navigationBars.firstMatch
        let tabBar = app.tabBars.firstMatch
        for attempt in 0 ... 12 {
            let bounds = isp.frame.union(publicIP.frame)
            let screen = app.frame
            let top = navigationBar.exists ? navigationBar.frame.maxY : screen.minY
            let bottom = tabBar.exists ? tabBar.frame.minY : screen.maxY
            let visible = CGRect(x: screen.minX, y: top, width: screen.width, height: bottom - top)
            if !bounds.isEmpty, visible.contains(bounds) { return bounds }
            guard attempt < 12, dashboard.exists, visible.height >= bounds.height else { return nil }

            let dy = bounds.minY < top ? min(60, top - bounds.minY + 8) : -min(60, bounds.maxY - bottom + 8)
            let middle = dashboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let from = middle.withOffset(CGVector(dx: 0, dy: -dy / 2))
            let to = middle.withOffset(CGVector(dx: 0, dy: dy / 2))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        return nil
    }
}
