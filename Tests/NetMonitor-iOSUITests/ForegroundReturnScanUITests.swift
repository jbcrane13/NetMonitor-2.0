import XCTest

// #718 user flows: the app scans the devices by itself. The UI-test scan (`UITEST_FAKE_DEVICES=1`)
// finds uitest-device-0…4, and `UITEST_SCAN_CLOCK=1` stamps the first saved scan 08:00 on 2026-11-20
// and each later one 10 minutes on, so a device's Last Seen shows which scan saved it.

private extension IOSUITestCase {
    /// The scan clock's start: the first saved scan's time.
    var firstScan: Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 8)) ?? .distantPast
    }

    func date(_ text: String) -> Date? {
        try? Date(text, strategy: Date.FormatStyle(date: .abbreviated, time: .shortened))
    }

    /// 192.168.1.10's row in the dashboard's device list.
    func firstDeviceRow() -> XCUIElement {
        let dashboard = app.tabBars.buttons["Dashboard"]
        dashboard.tap()
        dashboard.tap()
        let card = app.byID("dashboard_card_localDevices")
        scrollToElement(card)
        requireExists(card, timeout: 10, message: "The local devices card should exist").tap()
        return requireExists(app.byID("deviceList_row_device_192_168_1_10"), timeout: 8, message: "The list should show 192.168.1.10")
    }

    /// Opens 192.168.1.10's detail from the dashboard's device list and returns its Last Seen text;
    /// nil for a device no scan has saved, whose detail has no Last Seen.
    func lastSeenOfFirstDevice() -> (element: XCUIElement, value: String)? {
        firstDeviceRow().tap()
        requireExists(app.byID("screen_deviceDetail"), timeout: 8, message: "Detail should open")
        scrollToElement(app.byID("deviceDetail_row_lastSeen"))
        let value = app.staticTexts.matching(identifier: "deviceDetail_row_lastSeen")
            .matching(NSPredicate(format: "label != %@", "Last Seen")).firstMatch
        return value.waitForExistence(timeout: 3) ? (value, value.label) : nil
    }

    /// Reopens the device's detail until its Last Seen is `expected` or 20 seconds pass; returns the
    /// last text read. Detail is reopened each time: an open detail keeps the row it was opened with.
    func lastSeen(becoming expected: Date) -> String {
        let deadline = Date().addingTimeInterval(20)
        var text = lastSeenOfFirstDevice()?.value ?? ""
        while date(text) != expected, Date() < deadline {
            sleep(1)
            text = lastSeenOfFirstDevice()?.value ?? ""
        }
        return text
    }

    func keepEvidence(_ element: XCUIElement?, named name: String) {
        guard let element else { return }
        let attachment = XCTAttachment(screenshot: element.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Coming back from the background scans the devices again, with no scan control tapped.
/// `UITEST_RETURN_SCAN=1` lets the return's scan run under a UI test.
@MainActor
final class ForegroundReturnScanUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CLOCK": "1", "UITEST_RETURN_SCAN": "1"]
    }

    func testReturningFromTheBackgroundScansAgainWithoutATap() {
        // Entering the Map runs the first scan; the device it saved was last seen at the clock's start.
        requireExists(app.tabBars.buttons["Map"], timeout: 10, message: "The Map tab should exist").tap()
        requireExists(app.byID("screen_networkMap"), timeout: 10, message: "The Map should open")
        let before = lastSeen(becoming: firstScan)
        XCTAssertEqual(date(before), firstScan, "The first scan should save 192.168.1.10 at 08:00")
        keepEvidence(lastSeenOfFirstDevice()?.element, named: "718-ios-1-last-seen-before-background")

        // Leave the app and come back. No scan control is tapped, and the Map is not entered again.
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "The app should go to the background")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "The app should come back")

        // The return's scan saved the device again: 10 minutes on along the scan clock.
        let returned = firstScan.addingTimeInterval(600)
        let after = lastSeen(becoming: returned)
        XCTAssertEqual(date(after), returned, "The return should scan again: Last Seen was \(before), is \(after)")
        keepEvidence(lastSeenOfFirstDevice()?.element, named: "718-ios-2-last-seen-after-return")
        captureScreenshot(named: "718-ios-3-detail-after-return")
    }
}

/// A cold launch scans the devices, with no scan control tapped and the Map never opened.
/// `UITEST_LAUNCH_SCAN=1` lets the launch's scan run under a UI test.
@MainActor
final class LaunchScanUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CLOCK": "1", "UITEST_LAUNCH_SCAN": "1"]
    }

    func testAColdLaunchScansWithoutATap() {
        // Straight to the device's detail: the only scan so far is the launch's.
        let seen = lastSeen(becoming: firstScan)
        XCTAssertEqual(date(seen), firstScan, "The launch scan should save 192.168.1.10 at 08:00: Last Seen is '\(seen)'")
        keepEvidence(lastSeenOfFirstDevice()?.element, named: "718-ios-4-last-seen-after-launch")
        captureScreenshot(named: "718-ios-5-detail-after-launch")

        // The list shows it as a saved device, not one only found by a scan.
        let row = firstDeviceRow()
        let value = row.value as? String ?? ""
        XCTAssertFalse(value.localizedCaseInsensitiveContains("found"), "The launch scan should have saved the device: \(value)")
    }
}

/// Entering the Map five minutes after the last scan scans again, with no scan control tapped, and
/// sooner than that it doesn't. `UITEST_SCAN_AGE` ages the last scan for that rule, so the test
/// doesn't wait; the launch and return scans stay off, so only the Map's entry can scan.
@MainActor
class MapEntryScanUITestCase: IOSUITestCase {
    var scanAge: String { "0" }

    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CLOCK": "1", "UITEST_SCAN_AGE": scanAge]
    }

    /// Opens the Map, checks the first scan was saved at the clock's start, and opens the Map again.
    func enterTheMapTwice() {
        enterTheMap()
        XCTAssertEqual(date(lastSeen(becoming: firstScan)), firstScan, "The first entry's scan should save 192.168.1.10 at 08:00")
        enterTheMap()
        // Longer than the UI-test scan takes, so a scan this entry started is saved before it is looked for.
        sleep(2)
    }

    private func enterTheMap() {
        requireExists(app.tabBars.buttons["Map"], timeout: 10, message: "The Map tab should exist").tap()
        requireExists(app.byID("screen_networkMap"), timeout: 10, message: "The Map should open")
    }
}

final class StaleMapEntryScanUITests: MapEntryScanUITestCase {
    override var scanAge: String { "300" }

    func testEnteringTheMapFiveMinutesAfterAScanScansAgainWithoutATap() {
        enterTheMapTwice()
        captureScreenshot(named: "718-ios-6-map-after-stale-entry")
        let scannedAgain = firstScan.addingTimeInterval(600)
        let seen = lastSeen(becoming: scannedAgain)
        XCTAssertEqual(date(seen), scannedAgain, "Entering the Map with a stale scan should scan again: Last Seen is '\(seen)'")
        captureScreenshot(named: "718-ios-7-detail-after-stale-entry")
    }
}

final class FreshMapEntryScanUITests: MapEntryScanUITestCase {
    /// Far enough under five minutes for a slow run not to reach it.
    override var scanAge: String { "60" }

    func testEnteringTheMapSoonAfterAScanDoesNotScanAgain() {
        enterTheMapTwice()
        let seen = lastSeenOfFirstDevice()?.value ?? ""
        XCTAssertEqual(date(seen), firstScan, "Entering the Map with a fresh scan should not scan again: Last Seen is '\(seen)'")
        captureScreenshot(named: "718-ios-8-detail-after-fresh-entry")
    }
}

/// Coming back from a Shortcuts Wi-Fi reading that never came (#569): the simulator has no "Wi-Fi to
/// NetMonitor" shortcut, so the run fails as a cancelled one does. The return is an ordinary one and
/// scans, once the app has stopped waiting for the reading.
@MainActor
final class ShortcutsReturnScanUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CLOCK": "1", "UITEST_RETURN_SCAN": "1"]
    }

    func testReturningFromAShortcutsRunWithoutAReadingScans() {
        requireExists(app.tabBars.buttons["Map"], timeout: 10, message: "The Map tab should exist").tap()
        requireExists(app.byID("screen_networkMap"), timeout: 10, message: "The Map should open")
        XCTAssertEqual(date(lastSeen(becoming: firstScan)), firstScan, "The first scan should save 192.168.1.10 at 08:00")

        // Test the shortcut from the heatmap's setup: Shortcuts opens and has no such shortcut.
        openTool(card: "tools_card_wi-fi_heatmap", screen: "screen_heatmapSurvey")
        let test = app.byID("shortcutSetup_button_test")
        // The setup opens by itself only the first time.
        if !test.waitForExistence(timeout: 3) {
            requireExists(app.byID("heatmap_button_shortcutSetupStart"), message: "The heatmap should offer the setup").tap()
        }
        scrollToElement(test)
        requireExists(test, message: "The setup should offer a test").tap()
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "Shortcuts should open over the app")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "The app should come back")
        requireExists(app.byID("shortcutSetup_button_retry"), timeout: 15, message: "The test should report that no reading came")
        captureScreenshot(named: "569-ios-1-no-reading")
        app.byID("shortcutSetup_button_skip").tap()

        let returned = firstScan.addingTimeInterval(600)
        let seen = lastSeen(becoming: returned)
        XCTAssertEqual(date(seen), returned, "The return should scan: Last Seen is '\(seen)'")
        captureScreenshot(named: "569-ios-2-detail-after-return")
    }
}
