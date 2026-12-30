import XCTest

/// #628 user flow: a scan the network path changed under saves nothing, and its one replacement
/// saves the devices. The UI-test scan (`UITEST_FAKE_DEVICES=1`) finds uitest-device-0…4, which the
/// device list shows as found until a scan saves them. `UITEST_SCAN_PATH_CHANGE=1`
/// simulates a path change while every scan but a replacement runs, and holds the replacement 30 s.
/// `UITEST_SCAN_CLOCK=1` stamps the saved scan on 2026-11-20, so Last Seen proves the row came from
/// the replacement's reconcile.
@MainActor
final class ScanPathChangeUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CLOCK": "1", "UITEST_SCAN_PATH_CHANGE": "1"]
    }

    override var additionalLaunchArguments: [String] {
        ["--uitesting-events"]
    }

    private func ui(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// The scan clock's day (2026-11-20), formatted as detail formats it.
    private var scanDay: String {
        let day = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 8)) ?? .distantPast
        return day.formatted(date: .abbreviated, time: .omitted)
    }

    private func value(_ element: XCUIElement) -> String {
        element.value as? String ?? ""
    }

    func testAScanDroppedByAPathChangeSavesNothingAndItsReplacementSaves() {
        // A scan from the Map tab: the path changes while it runs, so it's dropped.
        requireExists(app.tabBars.buttons["Map"], timeout: 10, message: "The Map tab should exist").tap()
        let scanButton = ui("networkMap_button_scan")
        requireExists(scanButton, timeout: 10, message: "The map's Scan button should exist")
        if scanButton.isEnabled {
            scanButton.tap()
        }
        app.tabBars.buttons["Dashboard"].tap()
        let card = ui("dashboard_card_localDevices")
        scrollToElement(card)
        requireExists(card, timeout: 10, message: "The local devices card should exist").tap()

        // Nothing was saved: the device list shows it only as found by the scan.
        let row = ui("deviceList_row_device_192_168_1_10")
        requireExists(row, timeout: 5, message: "The device list should show 192.168.1.10")
        // A found-only row says "found" ("Found in this scan", or "Not checked recently · found …").
        XCTAssertTrue(value(row).localizedCaseInsensitiveContains("found"), "The dropped scan shouldn't save the device: \(value(row))")
        keepCroppedEvidence(row, named: "628-ios-1-dropped-not-saved")

        // The replacement saves it.
        let saved = NSPredicate(format: "NOT (value CONTAINS[c] %@)", "found")
        let expectation = XCTNSPredicateExpectation(predicate: saved, object: row)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: 60), .completed, "The replacement should save it: \(value(row))")
        keepCroppedEvidence(row, named: "628-ios-2-replacement-saved")

        row.tap()
        requireExists(ui("screen_deviceDetail"), timeout: 8, message: "Detail should open")
        let lastSeen = ui("deviceDetail_row_lastSeen")
        scrollToElement(lastSeen)
        let text = app.staticTexts.matching(identifier: "deviceDetail_row_lastSeen")
            .matching(NSPredicate(format: "label != %@", "Last Seen")).firstMatch
        requireExists(text, timeout: 5, message: "Last Seen should have a value")
        XCTAssertTrue(text.label.hasPrefix(scanDay), "The row should come from the replacement's reconcile: \(text.label)")
        keepCroppedEvidence(text, named: "628-ios-3-saved-last-seen")
    }
}

/// #785: the Timeline has no "Scan Complete" for a scan the network path changed under, and one for its
/// replacement. Each scan runs 6 s, so the Map shows it running and then ended; the replacement is held
/// 30 s, as above.
@MainActor
final class ScanPathChangeTimelineUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CLOCK": "1", "UITEST_SCAN_PATH_CHANGE": "1", "UITEST_SCAN_HOLD_SECONDS": "6"]
    }

    override var additionalLaunchArguments: [String] {
        ["--uitesting-events"]
    }

    func testTheTimelineLogsTheReplacementAndNotTheDroppedScan() {
        // Opening the Map starts a scan. Its scan button is a spinner while one runs, else "Refresh". The
        // Map lists none of the fixture's devices, and says so whenever no scan runs.
        requireExists(app.tabBars.buttons["Map"], timeout: 10, message: "The Map tab should exist").tap()
        let scanButton = app.byID("networkMap_button_scan")
        requireExists(scanButton, timeout: 10, message: "The Map should open")
        let spins = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label != 'Refresh'"), object: scanButton)
        XCTAssertEqual(XCTWaiter().wait(for: [spins], timeout: Self.scanStartTimeout), .completed, "The Map's scan should start")
        captureScreenshot(named: "785-ios-1-scan-running")
        requireExists(app.byID("networkMap_label_empty"), timeout: 15, message: "The dropped scan should end")
        XCTAssertEqual(scanButton.label, "Refresh", "No scan should be running")

        app.tabBars.buttons["Timeline"].tap()
        requireExists(app.byID("screen_networkTimeline"), timeout: 8, message: "Timeline should open")
        let entries = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Scan Complete'"))
        XCTAssertFalse(entries.firstMatch.waitForExistence(timeout: 3), "The dropped scan shouldn't be logged")
        captureScreenshot(named: "785-ios-2-dropped-not-logged")

        // The replacement was still held: the device list says "found" until it saves the device.
        app.tabBars.buttons["Dashboard"].tap()
        let card = app.byID("dashboard_card_localDevices")
        scrollToElement(card)
        requireExists(card, timeout: 10, message: "The local devices card should exist").tap()
        let row = app.byID("deviceList_row_device_192_168_1_10")
        requireExists(row, timeout: 5, message: "The device list should show 192.168.1.10")
        XCTAssertTrue((row.value as? String ?? "").localizedCaseInsensitiveContains("found"), "Not saved yet: \(row.value ?? "")")
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "NOT (value CONTAINS[c] %@)", "found"), object: row)
        XCTAssertEqual(XCTWaiter().wait(for: [saved], timeout: 60), .completed, "The replacement should save it: \(row.value ?? "")")

        // The Timeline reads the history as it appears.
        app.tabBars.buttons["Timeline"].tap()
        requireExists(entries.firstMatch, timeout: 30, message: "The replacement should be logged")
        XCTAssertEqual(entries.allElementsBoundByIndex.map(\.label), ["Scan Complete — 5 devices found"], "Only the replacement is logged")
        captureScreenshot(named: "785-ios-3-replacement-logged")
    }
}

/// #1115: the Map checks the gateway again when it is opened after a network change. Each scan ends with
/// a simulated path change, and `UITEST_GATEWAY=moves` gives a gateway whose address follows those changes.
/// Each scan runs 6 s, so the test sees the Map's own scan start and end.
@MainActor
final class NetworkChangeGatewayUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_GATEWAY": "moves", "UITEST_SCAN_PATH_CHANGE": "1", "UITEST_SCAN_HOLD_SECONDS": "6"]
    }

    func testTheMapShowsTheNewGatewayAfterANetworkChange() throws {
        let mapTab = requireExists(app.tabBars.buttons["Map"], timeout: 10, message: "The Map tab should exist")
        mapTab.tap()
        // The Map's own scan follows its gateway check. The scan button says "Refresh" unless a scan runs.
        let scanButton = app.byID("networkMap_button_scan")
        let spins = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label != 'Refresh'"), object: scanButton)
        XCTAssertEqual(XCTWaiter().wait(for: [spins], timeout: Self.scanStartTimeout), .completed, "The Map's scan should start")
        let anyGateway = "192\\.0\\.2\\.\\d+"
        let old = requireExists(
            app.text(carrying: "networkMap_label_summary", matching: anyGateway), timeout: 20, message: "The card should show the gateway"
        ).label
        requireExists(
            app.text(carrying: "networkMap_label_summary", matching: "Gateway: Reachable"), timeout: 10, message: "The gateway should answer"
        )
        // The path changes as the scan ends.
        let ends = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == 'Refresh'"), object: scanButton)
        XCTAssertEqual(XCTWaiter().wait(for: [ends], timeout: 20), .completed, "The Map's scan should end")

        app.tabBars.buttons["Dashboard"].tap()
        requireExists(app.byID("dashboard_card_healthScore"), timeout: 10, message: "The Dashboard should open")
        mapTab.tap()
        let new = app.texts(carrying: "networkMap_label_summary")
            .matching(NSPredicate(format: "label MATCHES %@ AND label != %@", anyGateway, old)).firstMatch
        requireExists(new, timeout: 20, message: "The card should show the new network's gateway, not \(old)")
        let result = app.text(carrying: "networkMap_label_summary", matching: "Gateway: Reachable")
        requireExists(result, timeout: 10, message: "The new gateway should answer")
        try attachCard(from: new, to: result)
    }

    /// The address and the result only: the line above them names the test Mac's own network.
    private func attachCard(from address: XCUIElement, to result: XCUIElement) throws {
        let screenshot = app.screenshot().image
        let box = address.frame.union(result.frame).applying(CGAffineTransform(scaleX: screenshot.scale, y: screenshot.scale))
        let image = try XCTAttachment(image: UIImage(cgImage: XCTUnwrap(screenshot.cgImage?.cropping(to: box), "Crop the card")))
        image.name = "1115-new-gateway"
        image.lifetime = .keepAlways
        add(image)
    }
}
