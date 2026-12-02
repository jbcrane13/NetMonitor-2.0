import XCTest

/// #515 user flow: the first scan after a relaunch logs only the device that really joined.
///
/// The app starts as a relaunch does (`UITEST_SEED_EARLIER_SCAN=1`): an earlier launch's scan saved
/// uitest-device-0…3 on the UI-test network and recorded that scan. The fake scan
/// (`UITEST_FAKE_DEVICES=1`) then finds uitest-device-0…4, so the Timeline shows one "Device
/// Joined", for uitest-device-4, and none for the four saved devices. The event listener runs
/// (`--uitesting-events`), and the scan runs from the Map tab, so nothing touches the real network.
@MainActor
final class RelaunchTimelineUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SEED_EARLIER_SCAN": "1"]
    }

    override var additionalLaunchArguments: [String] {
        ["--uitesting-events"]
    }

    private func openTimeline() {
        requireExists(app.tabBars.buttons["Timeline"], message: "Timeline tab should exist").tap()
        requireExists(
            app.descendants(matching: .any).matching(identifier: "screen_networkTimeline").firstMatch,
            timeout: 8, message: "Timeline should open"
        )
    }

    private var joinedEntries: XCUIElementQuery {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Device Joined'"))
    }

    func testTheFirstScanAfterARelaunchLogsOnlyTheNewDevice() {
        openTimeline()
        XCTAssertEqual(joinedEntries.count, 0, "Nothing has joined before the scan")

        requireExists(app.tabBars.buttons["Map"], message: "Map tab should exist").tap()
        let scan = app.descendants(matching: .any).matching(identifier: "networkMap_button_scan").firstMatch
        requireExists(scan, timeout: 8, message: "Map scan button should exist").tap()
        // A completed scan can bring up the App Store review prompt, which isn't a system alert.
        let notNow = app.buttons["Not Now"]
        if notNow.waitForExistence(timeout: 3) {
            notNow.tap()
        }

        openTimeline()
        requireExists(app.staticTexts["Device Joined: uitest-device-4"], timeout: 10, message: "The new device should be logged as joined")
        requireExists(
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Scan Complete'")).firstMatch,
            timeout: 5, message: "The scan should log Scan Complete"
        )
        XCTAssertEqual(joinedEntries.count, 1, "Only the new device joined: the four saved devices are no flood of joins")
        for index in 0 ..< 4 {
            XCTAssertFalse(app.staticTexts["Device Joined: uitest-device-\(index)"].exists, "uitest-device-\(index) was saved before the relaunch")
        }

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "515-relaunch-timeline-one-join"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
