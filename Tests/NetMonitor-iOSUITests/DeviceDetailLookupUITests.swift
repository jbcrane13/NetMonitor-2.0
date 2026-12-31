import XCTest

/// #720: saved device details and recovery from a cache-only listing through fixture discovery.
@MainActor
final class DeviceDetailLookupUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_SCAN_CACHED_DEVICE": "detail", "UITEST_SCAN_HOLD_SECONDS": "4"]
    }

    override var handlesSystemAlerts: Bool { false }
    override var additionalLaunchArguments: [String] { Self.fixtureNetworkArguments }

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

    func testSavedDetailsAndScanAgainFromCacheOnlyEntries() {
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

        // (b) A cached entry with no saved row opens too: its page shows what the list knows.
        let cached = row("192.0.2.99")
        scrollToElement(cached)
        requireExists(cached, timeout: 8, message: "The list should show the cached entry").tap()
        checkListedPage()
        retryScan(returningTo: cached, evidence: "720-ios-devices-scan-again")

        app.tabBars.buttons["Map"].tap()
        let mapRow = ui("networkMap_row_192.0.2.99")
        scrollToElement(mapRow)
        requireExists(mapRow, timeout: 8, message: "Map should list the cached device").tap()
        checkListedPage()
        retryScan(returningTo: mapRow, evidence: "720-ios-map-scan-again")
    }

    /// The page of a listed device with no saved details: its name, address and maker, and that they are old.
    private func checkListedPage() {
        requireExists(ui("screen_deviceDetail"), timeout: 8, message: "Detail should open for the cached entry")
        let name = requireExists(ui("deviceDetail_label_listedName"), timeout: 8, message: "The page should be the listed device's")
        XCTAssertEqual(name.label, "uitest-cached", "The page should show the name the list showed")
        XCTAssertEqual(ui("deviceDetail_label_listedDetails").label, "192.0.2.99 · Example Maker")
        XCTAssertTrue(text(containing: "From an earlier scan: this device hasn't answered").exists, "The page should say the details are old")
        XCTAssertFalse(ui("deviceDetail_label_notFound").exists, "A listed device must open")
        XCTAssertFalse(text(containing: "network changed").exists, "Nothing changed on the network")
    }

    private func retryScan(returningTo row: XCUIElement, evidence: String) {
        keepEvidence(named: evidence)
        let button = app.buttons["deviceDetail_button_scanAgain"]
        requireExists(button, timeout: 5, message: "Detail should offer Scan Again").tap()
        let scanning = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == false"), object: button)
        XCTAssertEqual(XCTWaiter().wait(for: [scanning], timeout: 5), .completed, "Scan Again should start discovery")
        requireExists(row, timeout: 15, message: "The refreshed list should return after the scan")
        XCTAssertTrue(waitForDisappearance(ui("screen_deviceDetail"), timeout: 5))
    }

    /// Keeps a screenshot of the simulator app.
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
