import XCTest

/// #718 user flow: coming back from the background scans the devices again, with no tap. The
/// UI-test scan (`UITEST_FAKE_DEVICES=1`) finds uitest-device-0…4, and `UITEST_SCAN_CLOCK=1` stamps
/// the first saved scan 08:00 on 2026-11-20 and each later one 10 minutes on, so a device's Last
/// Seen shows which scan saved it. `UITEST_RETURN_SCAN=1` lets the return's scan run under a UI test.
@MainActor
final class ForegroundReturnScanUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CLOCK": "1", "UITEST_RETURN_SCAN": "1"]
    }

    /// Opens 192.168.1.10's detail from the dashboard's device list and returns its Last Seen text.
    private func lastSeenOfFirstDevice() -> (element: XCUIElement, value: String) {
        let dashboard = app.tabBars.buttons["Dashboard"]
        dashboard.tap()
        dashboard.tap()
        let card = app.byID("dashboard_card_localDevices")
        scrollToElement(card)
        requireExists(card, timeout: 10, message: "The local devices card should exist").tap()
        requireExists(app.byID("deviceList_row_device_192_168_1_10"), timeout: 8, message: "The list should show 192.168.1.10").tap()
        requireExists(app.byID("screen_deviceDetail"), timeout: 8, message: "Detail should open")
        scrollToElement(app.byID("deviceDetail_row_lastSeen"))
        let value = app.staticTexts.matching(identifier: "deviceDetail_row_lastSeen")
            .matching(NSPredicate(format: "label != %@", "Last Seen")).firstMatch
        requireExists(value, timeout: 5, message: "Last Seen should have a value")
        return (value, value.label)
    }

    /// Reopens the device's detail until its Last Seen is `expected` or 20 seconds pass; returns the
    /// last text read.
    private func lastSeen(becoming expected: Date) -> String {
        let deadline = Date().addingTimeInterval(20)
        var text = lastSeenOfFirstDevice().value
        while date(text) != expected, Date() < deadline {
            sleep(1)
            text = lastSeenOfFirstDevice().value
        }
        return text
    }

    private func date(_ text: String) -> Date? {
        try? Date(text, strategy: Date.FormatStyle(date: .abbreviated, time: .shortened))
    }

    /// The scan clock's start: the first saved scan's time.
    private var firstScan: Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 8)) ?? .distantPast
    }

    func testReturningFromTheBackgroundScansAgainWithoutATap() {
        // Entering the Map runs the first scan; the device it saved was last seen at the clock's start.
        requireExists(app.tabBars.buttons["Map"], timeout: 10, message: "The Map tab should exist").tap()
        requireExists(app.byID("screen_networkMap"), timeout: 10, message: "The Map should open")
        XCTAssertEqual(date(lastSeen(becoming: firstScan)), firstScan, "The first scan should save 192.168.1.10 at 08:00")
        let before = lastSeenOfFirstDevice()
        keepEvidence(before.element, named: "718-ios-1-last-seen-before-background")

        // Leave the app and come back. Nothing is tapped in between, and the Map is not entered again.
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "The app should go to the background")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "The app should come back")

        // The return's scan saved the device again: 10 minutes on along the scan clock.
        let returned = firstScan.addingTimeInterval(600)
        let after = lastSeen(becoming: returned)
        XCTAssertEqual(date(after), returned, "The return should scan again: Last Seen was \(before.value), is \(after)")
        keepEvidence(lastSeenOfFirstDevice().element, named: "718-ios-2-last-seen-after-return")
        captureScreenshot(named: "718-ios-3-detail-after-return")
    }

    private func keepEvidence(_ element: XCUIElement, named name: String) {
        let attachment = XCTAttachment(screenshot: element.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
