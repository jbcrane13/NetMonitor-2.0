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

@MainActor
class MapLatencyUITestCase: PresenceUITestCase {
    override var handlesSystemAlerts: Bool { false }

    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CACHED_DEVICE": "1", "UITEST_FAKE_ISP": "1"]
    }

    // Select UITestBootstrap.networkProfileID so the Map scopes itself to the fixture devices.
    override var additionalLaunchArguments: [String] {
        let id = "00000491-0000-4000-8000-0000000000A4"
        let profiles = """
        [{"id":"\(id)","interfaceName":"manual-192.168.1.1","ipAddress":"192.168.1.1","connectionType":"wifi",
        "network":{"networkAddress":3232235776,"broadcastAddress":3232236031,"interfaceAddress":3232235777,"netmask":4294967040},
        "name":"UI Test Network","gatewayIP":"192.168.1.1","subnet":"192.168.1.0/24","isLocal":false,"discoveryMethod":"manual"}]
        """
        let hex = profiles.utf8.map { String(format: "%02x", $0) }.joined()
        return ["-netmonitor.networkProfiles", "<\(hex)>", "-selectedNetworkProfileID", id]
    }

    func checkMapLatencies(areVisible: Bool) {
        requireExists(app.tabBars.buttons["Map"], timeout: 10, message: "The Map tab should exist").tap()
        requireExists(ui("screen_networkMap"), timeout: 10, message: "The Network Map should open")
        if !areVisible {
            requireExists(
                ui("networkMap_label_notCheckedRecently"),
                timeout: 15,
                message: "The Map should show Not checked recently for the hour-old scan"
            )
        }

        let fixtures = [
            (ip: "192.168.1.10", name: "uitest-device-0", latency: "10 ms"),
            (ip: "192.168.1.99", name: "uitest-cached", latency: "7 ms")
        ]
        let age = areVisible ? "recent" : "old"
        var visibleLatencies: [String] = []
        for fixture in fixtures {
            let device = requireExists(
                app.buttons["networkMap_row_\(fixture.ip)"],
                timeout: 15,
                message: "The selected test network should show \(fixture.name)"
            )
            scrollToElement(device)
            let tabBar = app.tabBars.firstMatch
            for _ in 0 ..< 3 where device.frame.maxY > tabBar.frame.minY {
                app.swipeUp()
            }
            XCTAssertTrue(device.isHittable, "\(fixture.name) should be visible")
            XCTAssertLessThanOrEqual(device.frame.maxY, tabBar.frame.minY, "The row should be clear of the tab bar")
            XCTAssertTrue(rowShows(fixture.name, in: device), "The Map should still show \(fixture.name)")
            let image = XCTAttachment(screenshot: device.screenshot())
            image.name = "743-\(age)-\(fixture.name)"
            image.lifetime = .keepAlways
            add(image)
            if rowShows(fixture.latency, in: device) {
                visibleLatencies.append("\(fixture.name): \(fixture.latency)")
            }
        }

        let expected = areVisible ? fixtures.map { "\($0.name): \($0.latency)" } : []
        XCTAssertEqual(visibleLatencies, expected, "Only recent Map rows should show their readings")
    }

    private func rowShows(_ text: String, in device: XCUIElement) -> Bool {
        device.label.contains(text) || device.staticTexts[text].exists
    }
}

@MainActor
final class MapStaleLatencyUITests: MapLatencyUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        super.additionalLaunchEnvironment.merging(["UITEST_PRESENCE_OFFSET": "3600"]) { _, offset in offset }
    }

    func testOldRowsKeepTheirNamesAndHideTheirLatencies() {
        checkMapLatencies(areVisible: false)
    }
}

@MainActor
final class MapRecentLatencyUITests: MapLatencyUITestCase {
    func testRecentRowsKeepTheirLatenciesIncludingCachedRows() {
        checkMapLatencies(areVisible: true)
    }
}

@MainActor
final class NetworkMapGatewayHeaderUITests: IOSUITestCase {
    override var handlesSystemAlerts: Bool { false }

    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_GATEWAY": "silent", "UITEST_FAKE_DEVICES": "1", "UITEST_FAKE_ISP": "1"]
    }

    override var additionalLaunchArguments: [String] {
        let id = "00000491-0000-4000-8000-0000000000A4"
        let profiles = """
        [{"id":"\(id)","interfaceName":"manual-192.0.2.1","ipAddress":"192.0.2.1","connectionType":"wifi",
        "network":{"networkAddress":3221225984,"broadcastAddress":3221226239,"interfaceAddress":3221225985,"netmask":4294967040},
        "name":"Example Network","gatewayIP":"192.0.2.1","subnet":"192.0.2.0/24","isLocal":false,"discoveryMethod":"manual"}]
        """
        let hex = profiles.utf8.map { String(format: "%02x", $0) }.joined()
        return ["-netmonitor.networkProfiles", "<\(hex)>", "-selectedNetworkProfileID", id]
    }

    func testSilentGatewayShowsNoReply() throws {
        requireExists(app.tabBars.buttons["Map"], message: "The Map tab should exist").tap()
        // SwiftUI forwards the card identifier to its children on this screen.
        let summary = app.descendants(matching: .any).matching(identifier: "networkMap_label_summary")
        let texts = app.staticTexts.matching(identifier: "networkMap_label_summary")
        func text(_ label: String) -> XCUIElement {
            texts.matching(NSPredicate(format: "label == %@", label)).firstMatch
        }

        XCTAssertTrue(
            text("Gateway: No reply").waitForExistence(timeout: 15),
            "The gateway did not answer, so the card should say No reply"
        )
        XCTAssertFalse(text("Gateway: Reachable").exists)
        XCTAssertTrue(text("Example Network").exists, "Use the synthetic network before capturing the card")
        XCTAssertTrue(text("192.0.2.1").exists, "Use the fixture gateway before capturing the card")
        try attachSummary(summary.allElementsBoundByIndex)
    }

    private func attachSummary(_ elements: [XCUIElement]) throws {
        let bounds = elements.reduce(CGRect.null) { $0.union($1.frame) }
        XCTAssertFalse(bounds.isEmpty, "The card must have a frame")
        let screenshot = app.screenshot().image
        let pixels = bounds.applying(CGAffineTransform(scaleX: screenshot.scale, y: screenshot.scale))
        let cropped = try XCTUnwrap(screenshot.cgImage?.cropping(to: pixels), "Crop the summary card")
        let image = XCTAttachment(image: UIImage(cgImage: cropped))
        image.name = "1027-silent-gateway-card"
        image.lifetime = .keepAlways
        add(image)
    }
}
