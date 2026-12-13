import XCTest

// #722: the Home badge says what the app is doing, and fits at large text sizes.

extension IOSUITestCase {
    /// Every word the Home badge can show.
    static let monitoringBadgeWords = ["OFFLINE", "CELLULAR", "SCANNING", "NO GATEWAY", "MANUAL", "LIVE"]

    /// The Home badge: one element whose label is its word.
    var monitoringBadge: XCUIElement {
        app.byID("dashboard_label_connectionStatus")
    }

    /// The user starts a scan on the Map; the dashboard shows the same scan.
    func startScanFromMapAndReturnToDashboard(file: StaticString = #filePath, line: UInt = #line) {
        app.tabBars.buttons["Map"].tap()
        let scan = app.buttons["networkMap_button_scan"]
        XCTAssertTrue(scan.waitForExistence(timeout: 8), "The Map should offer a scan", file: file, line: line)
        scan.tap()
        app.tabBars.buttons["Dashboard"].tap()
    }

    /// The badge draws its word beside the 8 pt dot, whole: it is wide enough for the word's
    /// letters, inside the navigation bar and clear of the title. (The label alone would pass on a
    /// badge cut to "M…", which is 36 pt wide.)
    func assertMonitoringBadgeShowsItsWholeWord(file: StaticString = #filePath, line: UInt = #line) {
        let bar = app.navigationBars["Dashboard"]
        let title = bar.staticTexts["Dashboard"]
        XCTAssertTrue(title.exists, "The Dashboard title should be in the navigation bar", file: file, line: line)
        let badge = monitoringBadge.frame
        // Each monospaced caption letter is over 6 pt wide at the default size, after the dot and a 6 pt gap.
        let needed = 14 + 6 * CGFloat(monitoringBadge.label.count)
        XCTAssertGreaterThanOrEqual(badge.width, needed, "The badge should be wide enough for '\(monitoringBadge.label)'", file: file, line: line)
        XCTAssertTrue(bar.frame.contains(badge), "The badge \(badge) should be inside the navigation bar \(bar.frame)", file: file, line: line)
        XCTAssertFalse(badge.intersects(title.frame), "The badge \(badge) should not run into the title \(title.frame)", file: file, line: line)
    }

    /// Waits for the badge to say `word`.
    @discardableResult
    func waitForMonitoringBadge(_ word: String, timeout: TimeInterval) -> Bool {
        let says = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", word), object: monitoringBadge)
        return XCTWaiter().wait(for: [says], timeout: timeout) == .completed
    }
}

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
        assertMonitoringBadgeShowsItsWholeWord()
        captureScreenshot(named: "MonitoringBadge_AccessibilityL_Live")

        startScanFromMapAndReturnToDashboard()
        XCTAssertTrue(waitForMonitoringBadge("SCANNING", timeout: 8), "During a scan the badge should say SCANNING, got '\(monitoringBadge.label)'")
        assertMonitoringBadgeShowsItsWholeWord()
        captureScreenshot(named: "MonitoringBadge_AccessibilityL_Scanning")
    }
}
