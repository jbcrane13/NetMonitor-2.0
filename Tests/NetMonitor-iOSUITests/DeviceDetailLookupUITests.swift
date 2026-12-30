import XCTest

/// #720 user flow: tapping a Devices-list entry opens that device's own details, and an entry that can't
/// open says why. The UI-test scan (`UITEST_FAKE_DEVICES=1`) finds uitest-device-0…4 and saves
/// them; with `UITEST_SCAN_CACHED_DEVICE=1` it also lists "uitest-cached" (192.168.1.99), a cached
/// entry that didn't answer the scan and so has no saved row.
@MainActor
final class DeviceDetailLookupUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CACHED_DEVICE": "1"]
    }

    private func ui(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func text(containing fragment: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
    }

    /// Scans from the Map tab and waits for it to finish.
    private func scan() {
        let mapTab = requireExists(app.tabBars.buttons["Map"], timeout: 10, message: "The Map tab should exist")
        mapTab.tap()
        let scanButton = ui("networkMap_button_scan")
        // A tap just after launch can be lost; retry once.
        if !scanButton.waitForExistence(timeout: 5) {
            mapTab.tap()
        }
        requireExists(scanButton, timeout: 10, message: "The map's Scan button should exist").tap()
        let spinner = app.activityIndicators.firstMatch
        _ = spinner.waitForExistence(timeout: 3)
        XCTAssertTrue(waitForDisappearance(spinner, timeout: 20), "The scan should finish")
        let notNow = app.buttons["Not Now"]
        if notNow.waitForExistence(timeout: 2) {
            notNow.tap()
        }
    }

    /// Opens the Devices list from the dashboard's device card.
    private func openDeviceList() {
        app.tabBars.buttons["Dashboard"].tap()
        let card = ui("dashboard_card_localDevices")
        scrollToElement(card)
        requireExists(card, timeout: 10, message: "The local devices card should exist").tap()
    }

    private func row(_ ip: String) -> XCUIElement {
        ui("deviceList_row_device_\(ip.replacingOccurrences(of: ".", with: "_"))")
    }

    func testAListedDeviceOpensItsOwnDetailsAndACachedEntryExplainsWhyItCannot() {
        scan()
        openDeviceList()

        // (a) A device the scan found and saved opens its own details.
        let listed = row("192.168.1.12")
        requireExists(listed, timeout: 8, message: "The list should show 192.168.1.12")
        // A saved row's value starts with its presence; a found-only entry says "Found in this scan".
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH %@", "Online"), object: listed)
        XCTAssertEqual(XCTWaiter().wait(for: [saved], timeout: 8), .completed, "The scan should have saved 192.168.1.12: \(listed.value ?? "")")
        listed.tap()
        requireExists(ui("screen_deviceDetail"), timeout: 8, message: "Detail should open for 192.168.1.12")
        let name = ui("deviceDetail_label_displayName")
        requireExists(name, timeout: 8, message: "Detail should show the device's name")
        XCTAssertEqual(name.label, "uitest-device-2", "Detail should show the tapped device's name")
        let address = app.staticTexts.matching(identifier: "deviceDetail_row_ipAddress")
            .matching(NSPredicate(format: "label == %@", "192.168.1.12")).firstMatch
        requireExists(address, timeout: 5, message: "Detail should show the tapped device's address")
        let mac = app.staticTexts.matching(identifier: "deviceDetail_row_macAddress")
            .matching(NSPredicate(format: "label == %@", "AA:BB:CC:DD:EE:02")).firstMatch
        requireExists(mac, timeout: 5, message: "Detail should show the tapped device's MAC")
        XCTAssertFalse(ui("deviceDetail_label_notFound").exists, "A listed, saved device must open")
        keepEvidence(named: "720-ios-1-listed-device-opens")

        app.navigationBars.buttons.firstMatch.tap()

        // (b) A cached entry with no saved row can't open, and the screen says why.
        let cached = row("192.168.1.99")
        scrollToElement(cached)
        requireExists(cached, timeout: 8, message: "The list should show the cached entry").tap()
        requireExists(ui("screen_deviceDetail"), timeout: 8, message: "Detail should open for the cached entry")
        requireExists(
            text(containing: "didn't answer the latest scan and has no saved details yet"), timeout: 8,
            message: "The screen should explain why the entry can't open"
        )
        XCTAssertTrue(text(containing: "Scan again to open it").exists, "The screen should say what to do next")
        XCTAssertFalse(text(containing: "No device found at").exists, "The bare not-found text should be gone")
        XCTAssertFalse(text(containing: "network changed").exists, "Nothing changed on the network")
        keepEvidence(named: "720-ios-2-cached-entry-explains")
    }

    /// Keeps a whole-screen screenshot: the fixture's screen holds nothing private.
    private func keepEvidence(named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// #1058: under the UI-test fixture, a device's page gets its looked-up name from the test, not from
/// the DNS server of the network the test host is on.
@MainActor
final class DeviceDetailFixtureNameUITests: IOSUITestCase {
    private let resolvedName = "uitest-resolved.example"

    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_RESOLVED_NAME": resolvedName]
    }

    func testADevicesPageShowsTheFixturesLookedUpName() {
        let card = app.byID("dashboard_card_localDevices")
        scrollToElement(card)
        requireExists(card, timeout: 10, message: "The local devices card should exist").tap()
        requireExists(app.byID("deviceList_row_device_192_168_1_12"), timeout: 8, message: "The list should show 192.168.1.12").tap()
        requireExists(app.byID("screen_deviceDetail"), timeout: 8, message: "The device's page should open")

        let resolved = app.staticTexts.matching(identifier: "deviceDetail_row_resolvedHostname")
            .matching(NSPredicate(format: "label == %@", resolvedName)).firstMatch
        requireExists(resolved, timeout: 8, message: "The page should show the fixture's looked-up name")
        captureScreenshot(named: "1058-fixture-name")
    }
}
