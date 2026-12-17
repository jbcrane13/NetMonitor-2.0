import XCTest

// #722: the Home badge says what the app is doing, and fits at large text sizes.

/// Auto-Refresh set to Manual in Settings: the badge stops saying the app refreshes by itself.
@MainActor
final class MonitoringBadgeManualUITests: IOSUITestCase {
    /// The UI-test scan: a real one could still be running when the badge is read.
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1"]
    }

    func testBadgeSaysManualOnceAutoRefreshIsSetToManual() {
        XCTAssertTrue(monitoringBadge.waitForExistence(timeout: 10), "The Home badge should be on the dashboard")
        // Auto-Refresh is 1 minute under UI tests, and the simulator is on the host's network.
        XCTAssertTrue(waitForMonitoringBadge("LIVE", timeout: 20), "With Auto-Refresh on the badge should say LIVE, got '\(monitoringBadge.label)'")
        assertMonitoringBadgeShowsItsWholeWord()
        captureScreenshot(named: "MonitoringBadge_Live")

        app.buttons["dashboard_button_settings"].tap()
        XCTAssertTrue(app.byID("screen_settings").waitForExistence(timeout: 8), "Settings should open")
        app.scrollSettings(to: app.buttons["settings_picker_autoRefreshInterval"]).tap()
        let manual = app.buttons["Manual"]
        XCTAssertTrue(manual.waitForExistence(timeout: 5), "The Auto-Refresh menu should offer Manual")
        manual.tap()
        app.navigationBars.buttons.firstMatch.tap()

        XCTAssertTrue(waitForMonitoringBadge("MANUAL", timeout: 10), "Back on the dashboard the badge should say MANUAL, got '\(monitoringBadge.label)'")
        assertMonitoringBadgeShowsItsWholeWord()
        captureScreenshot(named: "MonitoringBadge_Manual")
    }
}

/// A device scan that runs for a while (`UITEST_SCAN_HOLD_SECONDS`): the badge says SCANNING while
/// it runs and LIVE once it ends.
@MainActor
final class MonitoringBadgeScanningUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_HOLD_SECONDS": "12"]
    }

    func testBadgeSaysScanningWhileAScanRuns() {
        XCTAssertTrue(monitoringBadge.waitForExistence(timeout: 10), "The Home badge should be on the dashboard")

        startScanFromMapAndReturnToDashboard()

        XCTAssertTrue(waitForMonitoringBadge("SCANNING", timeout: 8), "During a scan the badge should say SCANNING, got '\(monitoringBadge.label)'")
        assertMonitoringBadgeShowsItsWholeWord()
        captureScreenshot(named: "MonitoringBadge_Scanning")

        XCTAssertTrue(waitForMonitoringBadge("LIVE", timeout: 25), "After the scan the badge should say LIVE again, got '\(monitoringBadge.label)'")
        captureScreenshot(named: "MonitoringBadge_AfterScan")
    }
}

/// At an accessibility text size the badge stays whole, for its shortest word and for the
/// longest a test can drive: the dot and the whole word, inside the navigation bar and clear of
/// the title.
@MainActor
final class MonitoringBadgeLargeTextUITests: IOSUITestCase {
    override var additionalLaunchArguments: [String] {
        ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    }

    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_HOLD_SECONDS": "12"]
    }

    func testBadgeIsNotClippedAtAnAccessibilityTextSize() {
        XCTAssertTrue(monitoringBadge.waitForExistence(timeout: 10), "The Home badge should be on the dashboard")
        XCTAssertTrue(waitForMonitoringBadge("LIVE", timeout: 20), "With Auto-Refresh on the badge should say LIVE, got '\(monitoringBadge.label)'")
        assertMonitoringBadgeShowsItsWholeWord(letterWidth: Self.cappedLetterWidth)
        captureScreenshot(named: "MonitoringBadge_AccessibilityL_Live")

        startScanFromMapAndReturnToDashboard()
        XCTAssertTrue(waitForMonitoringBadge("SCANNING", timeout: 8), "During a scan the badge should say SCANNING, got '\(monitoringBadge.label)'")
        assertMonitoringBadgeShowsItsWholeWord(letterWidth: Self.cappedLetterWidth)
        captureScreenshot(named: "MonitoringBadge_AccessibilityL_Scanning")
    }
}

/// The longest word, NO GATEWAY (as long as MONITORING, which was cut short), at an accessibility
/// text size. `UITEST_NO_GATEWAY` gives the dashboard a router that answers one refresh in four.
@MainActor
final class MonitoringBadgeLargeTextNoGatewayUITests: IOSUITestCase {
    override var additionalLaunchArguments: [String] {
        ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    }

    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_NO_GATEWAY": "1"]
    }

    func testNoGatewayIsNotClippedAtAnAccessibilityTextSize() {
        XCTAssertTrue(monitoringBadge.waitForExistence(timeout: 10), "The Home badge should be on the dashboard")

        // Pull to refresh until a refresh finds the router that answered silent.
        let window = app.windows.firstMatch
        var wentQuiet = false
        for _ in 0..<10 where !wentQuiet {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 0.1, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
            wentQuiet = waitForMonitoringBadge("NO GATEWAY", timeout: 4)
        }
        XCTAssertTrue(
            wentQuiet,
            "Once the router that answered stops answering the badge should say NO GATEWAY, got '\(monitoringBadge.label)'"
        )
        assertMonitoringBadgeShowsItsWholeWord(letterWidth: Self.cappedLetterWidth)
        captureScreenshot(named: "MonitoringBadge_AccessibilityL_NoGateway")
    }
}

/// Manual with no gateway to show and nothing running (`UITEST_NO_GATEWAY=unavailable`), at an
/// accessibility text size: the gateway card says how to look, not that a scan is running.
@MainActor
final class ManualIdleGatewayCardUITests: IOSUITestCase {
    override var additionalLaunchArguments: [String] {
        ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    }

    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_NO_GATEWAY": "unavailable"]
    }

    func testManualWithNoGatewaySaysPullToRefreshNotScanning() {
        XCTAssertTrue(monitoringBadge.waitForExistence(timeout: 10), "The Home badge should be on the dashboard")
        app.buttons["dashboard_button_settings"].tap()
        XCTAssertTrue(app.byID("screen_settings").waitForExistence(timeout: 8), "Settings should open")
        app.scrollSettings(to: app.buttons["settings_picker_autoRefreshInterval"]).tap()
        let manual = app.buttons["Manual"]
        XCTAssertTrue(manual.waitForExistence(timeout: 5), "The Auto-Refresh menu should offer Manual")
        manual.tap()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(waitForMonitoringBadge("MANUAL", timeout: 10), "Back on the dashboard the badge should say MANUAL, got '\(monitoringBadge.label)'")

        let card = app.staticTexts["dashboard_label_gatewayAddress"]
        XCTAssertTrue(card.waitForExistence(timeout: 5), "The gateway card should show its address line")
        let idle = NSPredicate(format: "label == %@", "Pull to refresh")
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: idle, object: card)], timeout: 10), .completed,
            "With nothing running the card should say Pull to refresh, got '\(card.label)'"
        )
        // Still so a moment later: nothing is scanning in Manual.
        sleep(6)
        XCTAssertEqual(card.label, "Pull to refresh")
        XCTAssertGreaterThanOrEqual(card.frame.maxX, card.frame.minX + 150, "The line should be drawn whole, not cut to a few letters")
        captureScreenshot(named: "GatewayCard_Manual_Idle_AccessibilityL")
    }
}
