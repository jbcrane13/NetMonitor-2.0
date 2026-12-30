import Vision
import XCTest

// #722: the Home badge says what the app is doing, and fits at large text sizes.

/// Auto-Refresh set to Manual in Settings: the badge stops saying the app refreshes by itself.
@MainActor
final class MonitoringBadgeManualUITests: IOSUITestCase {
    /// The UI-test scan: a real one could still be running when the badge is read.
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_FAKE_ISP": "1", "UITEST_WIFI": "1"]
    }

    func testBadgeSaysManualOnceAutoRefreshIsSetToManual() {
        XCTAssertTrue(monitoringBadge.waitForExistence(timeout: 10), "The Home badge should be on the dashboard")
        // Auto-Refresh is 1 minute under UI tests, and `UITEST_WIFI` gives a connected path.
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
        ["UITEST_FAKE_DEVICES": "1", "UITEST_FAKE_ISP": "1", "UITEST_WIFI": "1", "UITEST_SCAN_HOLD_SECONDS": "12"]
    }

    func testBadgeSaysScanningWhileAScanRuns() {
        XCTAssertTrue(monitoringBadge.waitForExistence(timeout: 10), "The Home badge should be on the dashboard")

        startScanFromMapAndReturnToDashboard()

        XCTAssertTrue(waitForMonitoringBadge("SCANNING", timeout: Self.scanStartTimeout), "During a scan the badge should say SCANNING, got '\(monitoringBadge.label)'")
        assertMonitoringBadgeShowsItsWholeWord()
        captureScreenshot(named: "MonitoringBadge_Scanning")

        XCTAssertTrue(waitForMonitoringBadge("LIVE", timeout: 40), "After the scan the badge should say LIVE again, got '\(monitoringBadge.label)'")
        captureScreenshot(named: "MonitoringBadge_AfterScan")
    }
}

/// At an accessibility text size the badge stays whole, for its shortest word and for the
/// longest a test can drive: the dot and the whole word, inside the navigation bar and clear of
/// the title.
@MainActor
final class MonitoringBadgeLargeTextUITests: IOSUITestCase {
    override var handlesSystemAlerts: Bool { false }

    override var additionalLaunchArguments: [String] {
        ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    }

    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_FAKE_ISP": "1", "UITEST_WIFI": "1", "UITEST_SCAN_HOLD_SECONDS": "12"]
    }

    func testBadgeIsNotClippedAtAnAccessibilityTextSize() {
        XCTAssertTrue(monitoringBadge.waitForExistence(timeout: 10), "The Home badge should be on the dashboard")
        XCTAssertTrue(waitForMonitoringBadge("LIVE", timeout: 20), "With Auto-Refresh on the badge should say LIVE, got '\(monitoringBadge.label)'")
        assertMonitoringBadgeShowsItsWholeWord(letterWidth: Self.cappedLetterWidth)
        // The toolbar wrapper can carry the same identifier as the text.
        let badgeText = app.texts(carrying: "dashboard_label_connectionStatus").firstMatch
        XCTAssertEqual(badgeText.label, "LIVE")
        keepCroppedEvidence(monitoringBadge, named: "MonitoringBadge_AccessibilityL_Live")

        startScanFromMapAndReturnToDashboard()
        XCTAssertTrue(waitForMonitoringBadge("SCANNING", timeout: Self.scanStartTimeout), "During a scan the badge should say SCANNING, got '\(monitoringBadge.label)'")
        assertMonitoringBadgeShowsItsWholeWord(letterWidth: Self.cappedLetterWidth)
        XCTAssertEqual(badgeText.label, "SCANNING")
        keepCroppedEvidence(monitoringBadge, named: "MonitoringBadge_AccessibilityL_Scanning")
    }

    /// Past the badge's size cap, touch and hold shows the word large in the middle of the screen
    /// (the large content viewer). The viewer is not in the element tree, so the screen is read.
    func testTouchAndHoldShowsTheWordLarge() throws {
        XCTAssertTrue(waitForMonitoringBadge("LIVE", timeout: 20), "With Auto-Refresh on the badge should say LIVE, got '\(monitoringBadge.label)'")
        XCTAssertFalse(try screenShowsLarge("LIVE", in: XCUIScreen.main.screenshot()), "No large LIVE before the hold")

        // `press(forDuration:)` returns only after the finger lifts; the main run loop keeps
        // turning meanwhile, so this block reads the screen during the hold.
        var held: XCUIScreenshot?
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { held = XCUIScreen.main.screenshot() }
        monitoringBadge.press(forDuration: 5)

        let screenshot = try XCTUnwrap(held, "The screen should have been read during the hold")
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "MonitoringBadge_AccessibilityL_Held"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(try screenShowsLarge("LIVE", in: screenshot), "Touch and hold should show LIVE large")
    }

    /// Whether `word` is drawn in the middle of the screen at least 30 points high: far larger than
    /// the badge or any chip on the dashboard.
    private func screenShowsLarge(_ word: String, in screenshot: XCUIScreenshot) throws -> Bool {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let request = VNRecognizeTextRequest()
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        let screenHeight = app.frame.height
        return (request.results ?? []).contains { found in
            found.topCandidates(1).first?.string == word
                && (0.3 ... 0.7).contains(found.boundingBox.midY)
                && found.boundingBox.height * screenHeight >= 30
        }
    }
}

/// No network path (`UITEST_OFFLINE`): the badge says OFFLINE, not that anything is being watched.
@MainActor
final class MonitoringBadgeOfflineUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_FAKE_ISP": "1", "UITEST_OFFLINE": "1"]
    }

    func testBadgeSaysOfflineWithNoNetworkPath() {
        XCTAssertTrue(monitoringBadge.waitForExistence(timeout: 10), "The Home badge should be on the dashboard")
        XCTAssertTrue(waitForMonitoringBadge("OFFLINE", timeout: 10), "With no network path the badge should say OFFLINE, got '\(monitoringBadge.label)'")
        assertMonitoringBadgeShowsItsWholeWord()
        captureScreenshot(named: "MonitoringBadge_Offline")
    }
}
