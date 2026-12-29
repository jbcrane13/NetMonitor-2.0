import XCTest

/// #1025 user flow: nothing in the Devices list's header is covered or printed over, in either view.
@MainActor
class DeviceListHeaderUITestCase: FoundRowUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_FAKE_ISP": "1", "UITEST_SCAN_HOLD_SECONDS": "28"]
    }

    /// Pro view is saved on the simulator, so each test turns it off afterwards, wherever it stopped.
    /// Only tidying, so it asserts nothing.
    override func setUp() async throws {
        try await super.setUp()
        addTeardownBlock { @MainActor [self] in
            // A check can fail with the Map in front; the list is still open on the Dashboard tab.
            let dashboard = app.tabBars.buttons["Dashboard"]
            if !ui("deviceList_button_toggleViewMode").exists, dashboard.exists {
                dashboard.tap()
            }
            if ui("deviceList_label_proMode").exists {
                ui("deviceList_button_toggleViewMode").tap()
            }
        }
    }

    var count: XCUIElement { ui("deviceList_label_count") }
    var firstRow: XCUIElement { row("192.168.1.10") }

    /// The count, the PRO badge, the network label and the sort label are wholly between the bars and overlap
    /// neither each other nor `next`, and the sort label is one line.
    func assertHeaderIsClear(of next: XCUIElement, pro: Bool, named name: String) {
        // The PRO badge is part of the header, so read it only once the header is drawn. Each check sets
        // the view it needs, so one left in Pro view by a failed test doesn't affect the next.
        requireExists(count, timeout: 10, message: "The list should show its header")
        setProMode(pro)
        // In a scan check the Map checks the gateway before the scan starts.
        requireExists(next, timeout: Self.scanStartTimeout, message: "The list should show what follows the header")
        var parts = [count, ui("deviceList_label_network"), ui("deviceList_picker_sort")]
        if pro {
            parts.append(ui("deviceList_label_proMode"))
        }
        // A scroll can still be settling: the picture and the frames need the header below the bar.
        let bar = app.navigationBars["Local Devices"]
        let deadline = Date().addingTimeInterval(5)
        while count.frame.minY < bar.frame.maxY, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        for part in parts {
            // Waited for only when missing: a wait costs a second even so, and a scan's hold is short.
            XCTAssertTrue(part.exists || part.waitForExistence(timeout: 5), "The header should show its parts")
        }
        // Every frame is read together, before the picture: a scan can end while a test looks.
        let nextTop = next.frame.minY
        let shown = parts.map { (name: $0.identifier, frame: $0.frame) }
        let window = app.windows.firstMatch.frame
        let top = bar.frame.maxY
        let visible = CGRect(x: window.minX, y: top, width: window.width, height: app.tabBars.firstMatch.frame.minY - top)
        captureScreenshot(named: name)
        // A scan check means nothing if the scan ended meanwhile: the header had less under it.
        XCTAssertTrue(next.exists, "\(name): what followed the header (\"Scanning…\" in a scan check) went away during the check")
        // A part can be clipped, or under a bar, and still overlap nothing.
        for part in shown {
            XCTAssertTrue(visible.contains(part.frame), "\(part.name) should be in view: \(part.frame) in \(visible)")
        }
        // The network name is held to one line, so its height is the measure of one; the sort button adds
        // padding of its own. Checked before the overlaps, which would otherwise stop a run before it.
        XCTAssertLessThanOrEqual(shown[2].frame.height, shown[1].frame.height * 1.5 + 8, "The sort label should be one line")
        for (index, part) in shown.enumerated() {
            XCTAssertLessThanOrEqual(part.frame.maxY, nextTop, "\(part.name) should end above what follows")
            for other in shown.dropFirst(index + 1) {
                XCTAssertFalse(part.frame.intersects(other.frame), "\(part.name) and \(other.name) overlap")
            }
        }
    }

    /// One view a scan: looking at both outlasts the scan's hold.
    func assertHeaderIsClearDuringAScan(pro: Bool, named name: String) {
        openDeviceList()
        // With the list already open, coming back from the Map shows it at once: none of the scan's
        // hold goes on finding the way there.
        startScanFromMapAndReturnToDashboard()
        assertHeaderIsClear(of: ui("deviceList_label_scanning"), pro: pro, named: name)
    }
}

@MainActor
final class DeviceListHeaderUITests: DeviceListHeaderUITestCase {
    func testTheHeaderIsClearOfTheRows() {
        openDeviceList()
        assertHeaderIsClear(of: firstRow, pro: true, named: "1025-pro")
        assertHeaderIsClear(of: firstRow, pro: false, named: "1025-compact")
    }

    func testTheHeaderIsClearOfScanningInProView() {
        assertHeaderIsClearDuringAScan(pro: true, named: "1025-scanning-pro")
    }

    func testTheHeaderIsClearOfScanningInCompactView() {
        assertHeaderIsClearDuringAScan(pro: false, named: "1025-scanning-compact")
    }

    /// A network added by hand, on the loopback so the check of its gateway leaves this machine alone.
    /// The dashboard takes up the added network when the app next opens. A scan is held, so the header is
    /// over "Scanning…": the fixtures' devices are on another network.
    func testALongNetworkNameLeavesTheHeaderClear() throws {
        openAddNetworkSheetFromMap()
        // iOS 27 stamps the picker's id onto its segments, so find the segment by its label.
        let manualTab = app.buttons.matching(NSPredicate(format: "label == 'Manual'")).firstMatch
        requireExists(manualTab, message: "The sheet should offer a Manual tab").tap()
        clearAndTypeText("127.0.0.1", into: app.byID("addNetwork_textfield_gateway"))
        clearAndTypeText("127.0.0.0/24", into: app.byID("addNetwork_textfield_subnet"))
        clearAndTypeText("The Upstairs Workshop And Garden Office Network", into: app.byID("addNetwork_textfield_name"))
        requireExists(app.byID("networkSheet_button_addManual"), message: "The sheet should offer to add").tap()
        // The sheet closes after the gateway check (about 8 s when it drops ICMP) and the held scan.
        XCTAssertTrue(waitForDisappearance(app.navigationBars["Add Network"], timeout: 60), "The network should be added")

        app.terminate()
        app.launchArguments.removeAll { $0 == "--uitesting-reset" }
        try app.launchWithFixtureDevices()
        openDeviceList()
        // With the list already open, coming back from the Map shows it at once: none of the scan's
        // hold goes on finding the way there.
        startScanFromMapAndReturnToDashboard()
        let network = ui("deviceList_label_network")
        requireExists(network, timeout: 10, message: "The list should name its network")
        XCTAssertTrue(network.label.contains("Upstairs Workshop"), "The list should be on the added network: \(network.label)")
        assertHeaderIsClear(of: ui("deviceList_label_scanning"), pro: true, named: "1025-long-name-pro")

        // A second scan for Compact view: both views don't fit in one scan's hold.
        XCTAssertTrue(waitForDisappearance(ui("deviceList_label_scanning"), timeout: 40), "The first scan should end")
        startScanFromMapAndReturnToDashboard()
        assertHeaderIsClear(of: ui("deviceList_label_scanning"), pro: false, named: "1025-long-name-compact")
    }
}

/// The largest text the badge test uses.
@MainActor
final class DeviceListHeaderLargeTextUITests: DeviceListHeaderUITestCase {
    override var additionalLaunchArguments: [String] {
        ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    }

    func testTheHeaderIsClearOfTheRowsAtAnAccessibilityTextSize() {
        openDeviceList()
        assertHeaderIsClear(of: firstRow, pro: true, named: "1025-large-pro")
        assertHeaderIsClear(of: firstRow, pro: false, named: "1025-large-compact")
    }

    func testTheHeaderIsClearOfScanningInProViewAtAnAccessibilityTextSize() {
        assertHeaderIsClearDuringAScan(pro: true, named: "1025-large-scanning-pro")
    }

    func testTheHeaderIsClearOfScanningInCompactViewAtAnAccessibilityTextSize() {
        assertHeaderIsClearDuringAScan(pro: false, named: "1025-large-scanning-compact")
    }
}

/// Ten devices or more: the fixtures' saved and found rows, with the past one shown.
@MainActor
final class DeviceListHeaderManyDevicesUITests: DeviceListHeaderUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_FAKE_ISP": "1", "UITEST_SCAN_CACHED_DEVICE": "1", "UITEST_SEED_PAST_DEVICE": "1",
         "UITEST_SEED_RULE_DEVICES": "1", "UITEST_SEED_DEVICE_GROUP": "1", "UITEST_RULE_SCAN_DEVICES": "1"]
    }

    func testATwoDigitCountLeavesTheHeaderClear() {
        scan()
        openDeviceList()
        setProMode(true)
        let showPast = ui("deviceList_button_showPast")
        scrollToElement(showPast, maxSwipes: 10)
        requireExists(showPast, timeout: 5, message: "The list should offer to show past devices").tap()
        // Back up to the header: a flick moves about 50 pt on iOS 26, far more on iOS 27.
        let bar = app.navigationBars["Local Devices"]
        for _ in 0..<30 where !(count.exists && count.frame.minY >= bar.frame.maxY) {
            app.swipeDown(velocity: .fast)
        }
        // The scan can still be finding devices: wait for the count to reach two digits.
        let twoDigits = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label MATCHES %@", #".*\d{2} devices.*"#), object: count)
        XCTAssertEqual(XCTWaiter().wait(for: [twoDigits], timeout: 45), .completed, "Two digits expected: \(count.label)")
        assertHeaderIsClear(of: firstRow, pro: true, named: "1025-ten-pro")
        assertHeaderIsClear(of: firstRow, pro: false, named: "1025-ten-compact")
    }

    /// The printer is the last saved device by address and the first by name.
    func testTheSortPickerReordersTheRows() {
        scan()
        openDeviceList()
        let printer = row("192.168.1.30")
        requireExists(firstRow, timeout: 45, message: "The list should show the first device")
        requireExists(printer, timeout: 45, message: "The list should show the printer")
        XCTAssertLessThan(firstRow.frame.minY, printer.frame.minY, "By address, the printer comes later")

        ui("deviceList_picker_sort").tap()
        requireExists(app.buttons["Name"], message: "The sort menu should offer Name").tap()

        let deadline = Date().addingTimeInterval(10)
        while !(printer.exists && firstRow.exists && printer.frame.minY < firstRow.frame.minY), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        captureScreenshot(named: "1025-sorted-by-name")
        // A row the sort dropped has an empty frame, which would compare as first.
        XCTAssertTrue(printer.exists && firstRow.exists, "Sorting should keep both rows")
        XCTAssertLessThan(printer.frame.minY, firstRow.frame.minY, "By name, the printer comes first")
    }
}
