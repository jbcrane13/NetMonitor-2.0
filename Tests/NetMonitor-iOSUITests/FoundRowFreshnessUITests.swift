import XCTest

/// #730 user flow: a found device with no saved row drops its live indicators once its sighting is
/// old. The UI-test feed (`UITEST_FAKE_DEVICES=1`, `UITEST_SCAN_CACHED_DEVICE=1`) lists
/// "uitest-cached" (192.168.1.99, 7 ms), which no scan saves, sighted now.
@MainActor
class FoundRowUITestCase: PresenceUITestCase {
    var found: XCUIElement { row("192.168.1.99") }

    /// Whether the found row shows `text`, read from the row's label or its own texts.
    func foundRowShows(_ text: String) -> Bool {
        found.label.contains(text) || found.staticTexts[text].exists
    }

    /// Opens the Devices list in compact mode with the found row in view.
    func openListAtFoundRow() {
        openDeviceList()
        setProMode(false)
        scrollToElement(found)
        requireExists(found, timeout: 10, message: "The list should show the found device")
    }

    /// Pro mode is remembered between launches, so each test sets it and leaves it off.
    func setProMode(_ isOn: Bool) {
        let badge = ui("deviceList_label_proMode")
        if badge.exists != isOn {
            requireExists(ui("deviceList_button_toggleViewMode"), timeout: 5, message: "The list should offer its view mode").tap()
        }
        if isOn {
            requireExists(badge, timeout: 5, message: "Pro mode should be on")
        } else {
            XCTAssertTrue(waitForDisappearance(badge, timeout: 5), "Pro mode should be off")
        }
    }

    /// Keeps the found row's screenshot, scrolled clear of the floating tab bar first.
    func keepFoundRow(named name: String) {
        scrollToElement(found)
        let tabBar = app.tabBars.firstMatch
        for _ in 0 ..< 3 where found.frame.maxY > tabBar.frame.minY {
            app.swipeUp()
        }
        XCTAssertLessThanOrEqual(found.frame.maxY, tabBar.frame.minY, "The row should be clear of the tab bar for its screenshot")
        keepCroppedEvidence(found, named: name)
    }
}

/// An hour after the sighting (`UITEST_PRESENCE_OFFSET=3600`): "Not checked recently", with no
/// latency in either mode and, in Pro mode, the not-checked-recently dot.
@MainActor
final class FoundRowStaleUITests: FoundRowUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CACHED_DEVICE": "1", "UITEST_PRESENCE_OFFSET": "3600"]
    }

    func testAnOldFoundRowShowsNoLatencyInEitherMode() {
        openListAtFoundRow()
        expectValue(found, startsWith: "Not checked recently", "The sighting is an hour old")
        XCTAssertTrue(foundRowShows("uitest-cached"), "The row's texts should be readable: \(found.debugDescription)")
        XCTAssertFalse(foundRowShows("7 ms"), "An old sighting's latency is no news")
        keepFoundRow(named: "730-ios-1-stale-compact")

        setProMode(true)
        XCTAssertTrue(foundRowShows("uitest-cached"), "The Pro row's texts should be readable: \(found.debugDescription)")
        XCTAssertFalse(foundRowShows("7 ms"), "An old sighting's latency is no news in Pro mode either")
        keepFoundRow(named: "730-ios-2-stale-pro")
        setProMode(false)
    }
}

/// Just after the sighting: "Found in this scan", with its latency in both modes.
@MainActor
final class FoundRowFreshUITests: FoundRowUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CACHED_DEVICE": "1"]
    }

    func testAFreshFoundRowKeepsItsLatencyInBothModes() {
        openListAtFoundRow()
        expectValue(found, startsWith: "Found in this scan", "The sighting is fresh")
        XCTAssertTrue(foundRowShows("7 ms"), "A fresh sighting shows its latency: \(found.debugDescription)")
        keepFoundRow(named: "730-ios-3-fresh-compact")

        setProMode(true)
        XCTAssertTrue(foundRowShows("7 ms"), "A fresh sighting shows its latency in Pro mode: \(found.debugDescription)")
        keepFoundRow(named: "730-ios-4-fresh-pro")
        setProMode(false)
    }
}
