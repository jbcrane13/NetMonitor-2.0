import XCTest

@MainActor
class IOSUITestCase: XCTestCase {
    var app: XCUIApplication!

    /// Extra launch-environment entries applied before the app launches.
    /// Override in a subclass that needs a special app configuration for
    /// one test file (e.g. a deterministic device fixture) instead of
    /// duplicating this class's `setUp()`.
    var additionalLaunchEnvironment: [String: String] { [:] }

    /// Extra launch arguments, after `--uitesting --uitesting-reset`.
    var additionalLaunchArguments: [String] { [] }

    /// Selects `UITestBootstrap.networkProfileID`, so the Map scopes itself to the fixture devices.
    static var fixtureNetworkArguments: [String] {
        let id = "00000491-0000-4000-8000-0000000000A4"
        let profiles = """
        [{"id":"\(id)","interfaceName":"manual-192.168.1.1","ipAddress":"192.168.1.1","connectionType":"wifi",
        "network":{"networkAddress":3232235776,"broadcastAddress":3232236031,"interfaceAddress":3232235777,"netmask":4294967040},
        "name":"UI Test Network","gatewayIP":"192.168.1.1","subnet":"192.168.1.0/24","isLocal":false,"discoveryMethod":"manual"}]
        """
        let hex = profiles.utf8.map { String(format: "%02x", $0) }.joined()
        return ["-netmonitor.networkProfiles", "<\(hex)>", "-selectedNetworkProfileID", id]
    }

    /// Off: permission prompts stay untouched, and one that blocks a tap fails the test.
    var handlesSystemAlerts: Bool { true }

    /// A test can reject an unsafe launch before the app starts.
    func validateLaunchEnvironment() throws {}

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        if handlesSystemAlerts {
            addUIInterruptionMonitor(withDescription: "System Alerts") { alert in
                let preferredButtons = [
                    "Don\u{2019}t Allow", "Don't Allow", "Not Now", "Cancel", "OK", "Allow While Using App", "Allow"
                ]

                for title in preferredButtons {
                    let button = alert.buttons[title]
                    if button.exists {
                        button.tap()
                        return true
                    }
                }

                let firstButton = alert.buttons.firstMatch
                if firstButton.exists {
                    firstButton.tap()
                    return true
                }
                return false
            }
        } else {
            // With no handler of ours, XCTest answers a prompt that blocks a tap, and can press Allow.
            addUIInterruptionMonitor(withDescription: "Unexpected Alert") { alert in
                let text = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
                XCTFail("An alert blocked the test, and nobody answered it: \(alert.label) \(text)")
                return true
            }
        }
        app.launchArguments += ["--uitesting", "--uitesting-reset"] + additionalLaunchArguments
        app.launchEnvironment["UITEST_MODE"] = "1"
        app.launchEnvironment["XCUITest"] = "1"
        app.launchEnvironment["UITEST_FAKE_ISP"] = "1"
        app.launchEnvironment["UITEST_FAKE_PING"] = "1"
        app.launchEnvironment["UITEST_FAKE_DEVICES"] = "1"
        for (key, value) in additionalLaunchEnvironment {
            app.launchEnvironment[key] = value
        }
        try validateLaunchEnvironment()
        try app.launchWithFixtureDevices()
        // Throw rather than assert: an assertion failure recorded in an async `setUp()` stalls the run
        // after "Tear Down" until the xcodebuild timeout, while a thrown error fails the test at once.
        // So subclasses do their per-test navigation in `setUpWithError()` or in the test, not here.
        guard app.wait(for: .runningForeground, timeout: 10) else {
            throw LaunchFailure()
        }
    }

    private struct LaunchFailure: Error, CustomStringConvertible {
        var description: String { "App should launch to foreground" }
    }

    override func tearDown() async throws {
        try await super.tearDown()
        app = nil
    }

    /// Fails with its text and a screenshot if `source` shows an alert, and never answers it. For a
    /// run with `handlesSystemAlerts` off: SpringBoard shows the system's alerts, such as a
    /// permission prompt.
    func requireNoAlert(
        in source: XCUIApplication = XCUIApplication(bundleIdentifier: "com.apple.springboard"),
        after step: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let alert = source.alerts.firstMatch
        guard alert.exists else { return }
        let text = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "unexpected-alert"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTFail("An alert appeared after \(step): \(text)", file: file, line: line)
    }

    @discardableResult
    func requireExists(
        _ element: XCUIElement,
        timeout: TimeInterval = 5,
        message: String
    ) -> XCUIElement {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), message)
        return element
    }

    @discardableResult
    func waitForDisappearance(_ element: XCUIElement, timeout: TimeInterval = 3) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)
        return result == .completed
    }

    func tab(_ title: String) -> XCUIElement {
        UIDevice.current.userInterfaceIdiom == .pad ? app.byID("contentView_tab_\(title.lowercased())") : app.tabBars.buttons[title]
    }

    /// On iPad a tap is sometimes dropped (#1131).
    func tap(_ element: XCUIElement, until result: XCUIElement) {
        element.tap()
        for _ in 0 ..< 4 where !result.waitForExistence(timeout: 2) && element.isHittable { element.tap() }
    }

    /// Opens the Map's networks menu and taps Add Network once the menu has finished appearing: a tap
    /// while the menu animates in can be lost, leaving the menu open and no sheet.
    func openAddNetworkSheetFromMap(file: StaticString = #filePath, line: UInt = #line) {
        tab("Map").tap()
        let menu = app.buttons["networkMap_menu_networks"]
        XCTAssertTrue(menu.waitForExistence(timeout: 8), "Networks menu should exist", file: file, line: line)
        menu.tap()
        let item = app.buttons["networkMap_button_addNetwork"]
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: item)
        let shown = XCTWaiter().wait(for: [hittable], timeout: 5)
        XCTAssertEqual(shown, .completed, "Add Network should be in the networks menu", file: file, line: line)
        tap(item, until: app.navigationBars["Add Network"])
        XCTAssertTrue(
            app.navigationBars["Add Network"].waitForExistence(timeout: 8),
            "Add Network sheet should appear",
            file: file,
            line: line
        )
    }

    func clearAndTypeText(_ text: String, into element: XCUIElement) {
        requireExists(element, timeout: 5, message: "Expected text input before typing")
        element.tap()

        if let currentValue = element.value as? String,
           !currentValue.isEmpty,
           currentValue != element.placeholderValue {
            let deleteSequence = String(repeating: XCUIKeyboardKey.delete.rawValue, count: currentValue.count)
            element.typeText(deleteSequence)
        }

        // An empty `text` only clears the field.
        if !text.isEmpty {
            element.typeText(text)
        }
    }

    func scrollToElement(_ element: XCUIElement, maxSwipes: Int = 5) {
        if element.exists && element.isHittable {
            return
        }

        let scrollContainer: XCUIElement = {
            let table = app.tables.firstMatch
            if table.exists {
                return table
            }
            let collection = app.collectionViews.firstMatch
            if collection.exists {
                return collection
            }
            return app.scrollViews.firstMatch
        }()

        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable {
                return
            }
            if scrollContainer.exists {
                scrollContainer.swipeUp()
            } else {
                app.swipeUp()
            }
        }

        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable {
                return
            }
            if scrollContainer.exists {
                scrollContainer.swipeDown()
            } else {
                app.swipeDown()
            }
        }
    }

    // MARK: - Tools grid

    /// The tappable button of a Tools-grid card. The card's `NavigationLink` button carries an identifier
    /// made of its children's (`tools_card_ping-tools_card_ping-…`), and the plain identifier sits on the
    /// card's two images and two texts, so `[cardID]` finds four elements and `byID` a non-button.
    func toolCard(_ cardID: String) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "identifier == %@ OR identifier BEGINSWITH %@", cardID, cardID + "-")
        ).firstMatch
    }

    /// Selects the Tools tab and scrolls the grid until the card lies wholly between the bars
    /// (`revealWhole`), failing the test if it never does.
    @discardableResult
    func revealToolCard(_ cardID: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let toolsTab = app.tabBars.buttons["Tools"]
        XCTAssertTrue(toolsTab.waitForExistence(timeout: 5), "Tools tab should exist", file: file, line: line)
        toolsTab.tap()
        let grid = app.scrollViews.matching(identifier: "screen_tools").firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: 8), "Tools screen should appear", file: file, line: line)

        let card = toolCard(cardID)
        let anyCard = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tools_card_'"))
        revealWhole(card, named: cardID, in: grid, marker: anyCard, file: file, line: line)
        return card
    }

    /// Scrolls until the element lies wholly between the navigation bar and the tab bar, and is hittable,
    /// failing the test if it never does. A lazy grid doesn't render what is off screen, and a flick's
    /// distance changes between runtimes (about 50 pt on iOS 26, 500 pt on iOS 27.2) and can carry an
    /// element under a bar. So this drags 250 pt at a time, without momentum, towards the element: down
    /// while it's missing or below, back up once it's above. A missing element is looked for further
    /// down first; when a drag no longer moves `marker`'s first element (an end), the search turns round.
    func revealWhole(
        _ element: XCUIElement, named name: String, in scrollView: XCUIElement, marker: XCUIElementQuery,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        var searchUp = false
        for _ in 0..<24 {
            let top = app.navigationBars.firstMatch.frame.maxY
            let tabBar = app.tabBars.firstMatch // An iPad has a sidebar instead.
            let bottom = tabBar.exists ? tabBar.frame.minY : app.frame.maxY
            let isAbove = element.exists && element.frame.minY < top
            if element.exists, !isAbove, element.frame.maxY <= bottom, element.isHittable {
                return
            }
            // Finger moves up to go down the view, and down to go back up.
            let goUp = element.exists ? isAbove : searchUp
            let first = marker.firstMatch
            let before = first.exists ? "\(first.identifier)@\(first.frame.minY)" : ""
            let middle = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let from = middle.withOffset(CGVector(dx: 0, dy: goUp ? -125 : 125))
            let to = middle.withOffset(CGVector(dx: 0, dy: goUp ? 125 : -125))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
            let after = first.exists ? "\(first.identifier)@\(first.frame.minY)" : ""
            if !element.exists, before == after {
                searchUp.toggle()
            }
        }
        let position = element.exists ? "at \(element.frame)" : "not rendered"
        XCTFail("\(name) should be wholly visible (\(position))", file: file, line: line)
    }

    /// Opens a tool from its Tools-grid card and waits for the tool's screen.
    func openTool(card cardID: String, screen screenID: String, file: StaticString = #filePath, line: UInt = #line) {
        revealToolCard(cardID, file: file, line: line).tap()
        XCTAssertTrue(
            app.byID(screenID).waitForExistence(timeout: 8),
            "\(screenID) should appear after opening \(cardID)",
            file: file,
            line: line
        )
    }

    /// Opens the survey the app seeds under `UITEST_SEED_HEATMAP=1` (set it in the class's
    /// `additionalLaunchEnvironment`): Tools → Wi-Fi Heatmap → Open Saved Survey → "UITest Weak Corner".
    func openSeededHeatmapSurvey(file: StaticString = #filePath, line: UInt = #line) {
        openTool(card: "tools_card_wi-fi_heatmap", screen: "screen_heatmapSurvey", file: file, line: line)
        let skip = app.byID("shortcutSetup_button_skip")
        if skip.waitForExistence(timeout: 3) {
            skip.tap()
            waitForDisappearance(skip, timeout: 3)
        }
        let open = app.buttons["heatmap_button_opensurvey"]
        XCTAssertTrue(open.waitForExistence(timeout: 5), "Open Saved Survey should be offered", file: file, line: line)
        open.tap()
        let survey = app.staticTexts["UITest Weak Corner"].firstMatch
        XCTAssertTrue(survey.waitForExistence(timeout: 8), "The seeded survey should be listed", file: file, line: line)
        survey.tap()
    }

    #if targetEnvironment(simulator)
    /// The installed app's data container. On a simulator it is a folder the test can read and write.
    func appContainer() throws -> URL {
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let installed = try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)
        return try XCTUnwrap(installed.first { container in
            let metadata = container.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
            let layout = NSDictionary(contentsOf: metadata)
            return layout?["MCMMetadataIdentifier"] as? String == "com.blakemiller.netmonitor"
        }, "Find the installed app's disposable simulator container")
    }
    #endif

    func tapTrailingEdge(of element: XCUIElement) {
        requireExists(element, timeout: 5, message: "Expected element before tapping trailing edge")
        let coordinate = element.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        coordinate.tap()
    }

    /// Captures a screenshot and attaches it to the test for visual review.
    func captureScreenshot(named name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func waitForEither(_ elements: [XCUIElement], timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if elements.contains(where: { $0.exists }) {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return false
    }
}

extension XCUIElement {
    /// Flips a `Toggle`. On iOS 26+ the identified `Switch` is the full-width row, so a tap at its centre
    /// lands on the label and changes nothing; the unnamed `Switch` inside it is the control. Waits for
    /// the value to change and fails the test if it doesn't.
    func flipSwitch(file: StaticString = #filePath, line: UInt = #line) {
        let before = value as? String
        let control = switches.firstMatch
        if control.exists {
            control.tap()
        } else {
            coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        let changed = NSPredicate(format: "value != %@", before ?? "")
        let result = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: changed, object: self)], timeout: 3)
        XCTAssertEqual(result, .completed, "\(self) should change value after the tap", file: file, line: line)
    }
}

// MARK: - Fixture devices and local sends (#1056)

extension IOSUITestCase {
    /// Opens the Map and returns the row of the fixture's first device, uitest-device-0. The class has
    /// to select the fixture's network (`fixtureNetworkArguments`): on another one the Map hides them.
    @discardableResult
    func openMapWithFixtureDevices(file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        app.tabBars.buttons["Map"].tap()
        let row = app.buttons["networkMap_row_192.168.1.10"]
        XCTAssertTrue(row.waitForExistence(timeout: Self.scanStartTimeout), "The Map should list uitest-device-0", file: file, line: line)
        return row
    }

    /// Opens uitest-device-0's page from the Map. Scan Ports, Discover Services and Wake there are
    /// real: a test may check them but never press them.
    func openFixtureDevice(file: StaticString = #filePath, line: UInt = #line) {
        openMapWithFixtureDevices(file: file, line: line).tap()
        let page = app.byID("screen_deviceDetail")
        XCTAssertTrue(page.waitForExistence(timeout: 8), "The device's page should open", file: file, line: line)
        let address = app.text(carrying: "deviceDetail_row_ipAddress", matching: "192\\.168\\.1\\.10")
        XCTAssertTrue(address.waitForExistence(timeout: 8), "The page should show the device's address", file: file, line: line)
    }

    /// For `scanFromTheMap()`: each scan runs long enough to see, and is saved with a time 10 minutes
    /// after the one before.
    static var datedScans: [String: String] { ["UITEST_SCAN_HOLD_SECONDS": "3", "UITEST_SCAN_CLOCK": "1"] }

    /// Taps the Map's Scan button, sees that scan run and end, and finds its result: uitest-device-0's
    /// Last Seen is this scan's time. The Map's own scan already listed the devices, so their rows alone
    /// don't show that this one finished. The class has to launch with `datedScans`.
    func scanFromTheMap(file: StaticString = #filePath, line: UInt = #line) {
        expectFixtureDeviceSaved(byScan: 1, file: file, line: line)
        let row = openMapWithFixtureDevices(file: file, line: line)
        let spinner = app.activityIndicators.firstMatch
        XCTAssertTrue(waitForDisappearance(spinner, timeout: 10), "The Map's own scan should end", file: file, line: line)
        app.buttons["networkMap_button_scan"].tap()
        XCTAssertTrue(spinner.waitForExistence(timeout: Self.scanStartTimeout), "The tapped scan should run", file: file, line: line)
        XCTAssertTrue(waitForDisappearance(spinner, timeout: 20), "The tapped scan should end", file: file, line: line)
        expectFixtureDeviceSaved(byScan: 2, file: file, line: line)
        XCTAssertTrue(row.exists, "The Map should list uitest-device-0 after the scan", file: file, line: line)
    }

    /// Waits until uitest-device-0's page shows the time this launch's scan `number` was saved with, and goes
    /// back to the Map. A scan is saved a moment after its spinner ends, and a page opened before that can
    /// keep what it showed, so this opens the page up to three times.
    private func expectFixtureDeviceSaved(byScan number: Int, file: StaticString, line: UInt) {
        let start = DateComponents(year: 2026, month: 11, day: 20, hour: 8, minute: (number - 1) * 10)
        let time = Calendar.current.date(from: start)?.formatted(date: .abbreviated, time: .shortened) ?? ""
        let value = app.staticTexts.matching(identifier: "deviceDetail_row_lastSeen")
            .matching(NSPredicate(format: "label != 'Last Seen'")).firstMatch
        var shown = ""
        for _ in 0 ..< 3 where shown != time {
            openFixtureDevice(file: file, line: line)
            let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label == %@", time), object: value)
            _ = XCTWaiter().wait(for: [saved], timeout: 5)
            shown = value.exists ? value.label : "nothing"
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(waitForDisappearance(app.byID("screen_deviceDetail"), timeout: 5), "Back should show the Map", file: file, line: line)
        }
        XCTAssertEqual(shown, time, "uitest-device-0's Last Seen should be scan \(number)'s time", file: file, line: line)
    }

    /// Starts the open Bonjour tool's search and returns what it finds: the stand-in's one printer (#1063).
    /// "Discovering services..." isn't a result.
    @discardableResult
    func startBonjourSearch() -> XCUIElement {
        requireExists(app.buttons["bonjour_button_run"], message: "The Bonjour tool should have a run button").tap()
        return requireExists(app.staticTexts["uitest-printer"], timeout: 10, message: "The search should list uitest-printer")
    }

    /// Stops the running Bonjour search: the button offers Stop, then Start again.
    func stopBonjourSearch(file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons["bonjour_button_run"]
        XCTAssertTrue(button.label.contains("Stop Discovery"), "A search should be running: \(button.label)", file: file, line: line)
        button.tap()
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Start Discovery'"), object: button)
        XCTAssertEqual(XCTWaiter().wait(for: [stopped], timeout: 5), .completed, "The search should stop", file: file, line: line)
    }

    /// Sends the Wake tool's packet to this Mac only. Throws before Send unless the address field reads
    /// exactly 127.0.0.1: its default is a broadcast to the real network.
    func sendWakePacketToThisMac(file: StaticString = #filePath, line: UInt = #line) throws {
        requireExists(app.buttons["wol_input_broadcast_button_clear"], message: "The broadcast field should offer Clear").tap()
        let field = app.textFields["wol_input_broadcast"]
        field.tap()
        field.typeText("127.0.0.1")
        guard field.value as? String == "127.0.0.1" else {
            throw UnsafeUITest("The Wake packet would go to \(field.value ?? "nothing"), not to this Mac. Refusing to send it.")
        }
        app.buttons["wol_button_send"].tap()
        XCTAssertTrue(
            app.staticTexts["Wake packet sent!"].waitForExistence(timeout: 10), "The packet should be sent", file: file, line: line
        )
    }
}

struct UnsafeUITest: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

// MARK: - Home badge (#722)

extension IOSUITestCase {
    /// A floor for a letter at the size the badge stops growing at (xLarge, a 13 pt caption): a
    /// word cut to fit, or drawn at the default size, is narrower than its letters at this width.
    static let cappedLetterWidth: CGFloat = 7.7

    /// Every word the Home badge can show.
    static let monitoringBadgeWords = ["OFFLINE", "CELLULAR", "SCANNING", "NO GATEWAY", "MANUAL", "LIVE"]

    /// The Home badge: one element whose label is its word.
    var monitoringBadge: XCUIElement {
        app.byID("dashboard_label_connectionStatus")
    }

    /// The user starts a scan on the Map and returns to the dashboard, which shows the same scan.
    /// Callers set `UITEST_FAKE_DEVICES=1` and a long `UITEST_SCAN_HOLD_SECONDS`.
    ///
    /// Opening the Map starts a scan of its own, and a tap while one runs is ignored, so wait for
    /// the Map to settle first. The tapped scan runs in its own task: leaving the Map doesn't cut
    /// it short, as it does the scan the Map starts on opening.
    func startScanFromMapAndReturnToDashboard(file: StaticString = #filePath, line: UInt = #line) {
        app.tabBars.buttons["Map"].tap()
        let scan = app.buttons["networkMap_button_scan"]
        XCTAssertTrue(scan.waitForExistence(timeout: 8), "The Map should offer a scan", file: file, line: line)
        XCTAssertTrue(waitForMapToSettle(), "The Map's own scan should end", file: file, line: line)
        scan.tap()
        app.tabBars.buttons["Dashboard"].tap()
    }

    /// Waits until the Map has said its list is empty for `scanStartTimeout` without a break.
    ///
    /// With the fake-devices fixture on the detected network, the Map lists nothing and says so
    /// whenever no scan runs. That includes the gateway check before its own scan (about 9 s when
    /// the router ignores pings), which a single sighting can't tell from the end of that scan.
    func waitForMapToSettle() -> Bool {
        let empty = app.byID("networkMap_label_empty")
        // One gateway check, the scan's hold (12 s) and the settle time, with room to spare.
        let deadline = Date().addingTimeInterval(Self.scanStartTimeout * 2 + 12)
        var emptySince: Date?
        while Date() < deadline {
            if !empty.exists {
                emptySince = nil
            } else if let since = emptySince {
                if Date().timeIntervalSince(since) > Self.scanStartTimeout { return true }
            } else {
                emptySince = Date()
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        return false
    }

    /// How long a tapped scan may take to show: the gateway check, with room to spare.
    static let scanStartTimeout: TimeInterval = 30

    /// The badge draws its word beside the 8 pt dot, whole: it is wide enough for the word's
    /// letters, inside the navigation bar and clear of the title. (The label alone would pass on a
    /// badge cut to "M…", which is 36 pt wide.)
    /// - Parameter letterWidth: a floor for one monospaced bold caption letter, which is 0.6 of its
    ///   point size wide: 11 pt at the default text size.
    func assertMonitoringBadgeShowsItsWholeWord(
        letterWidth: CGFloat = 6.5, file: StaticString = #filePath, line: UInt = #line
    ) {
        let bar = app.navigationBars["Dashboard"]
        let title = bar.staticTexts["Dashboard"]
        XCTAssertTrue(title.exists, "The Dashboard title should be in the navigation bar", file: file, line: line)
        let badge = monitoringBadge.frame
        let needed = 14 + letterWidth * CGFloat(monitoringBadge.label.count)
        XCTAssertGreaterThanOrEqual(badge.width, needed, "The badge should be wide enough for '\(monitoringBadge.label)'", file: file, line: line)
        XCTAssertTrue(bar.frame.contains(badge), "The badge \(badge) should be inside the navigation bar \(bar.frame)", file: file, line: line)
        XCTAssertFalse(badge.intersects(title.frame), "The badge \(badge) should not run into the title \(title.frame)", file: file, line: line)
    }

    /// Waits for the badge to say `word`.
    @discardableResult
    func waitForMonitoringBadge(_ word: String, timeout: TimeInterval) -> Bool {
        let says = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", word), object: monitoringBadge)
        return XCTWaiter().wait(for: [says], timeout: timeout) == .completed
    }
}

extension XCUIApplication {
    /// The only place a UI test launches the app (#1056). The Map scans when it opens, so without
    /// fixture devices the app would scan the network the test host is on. The app's other stand-ins,
    /// such as the one for its search for Macs, need `--uitesting`.
    func launchWithFixtureDevices() throws {
        guard launchArguments.contains("--uitesting"),
              ["UITEST_FAKE_DEVICES", "UITEST_SCAN_DEADLINE"].contains(where: { launchEnvironment[$0] == "1" })
        else {
            throw UnsafeUITest("Without --uitesting and fixture devices the app would use the real network. Refusing to launch it.")
        }
        launch()
    }

    /// Some element that carries the accessibility ID, of any type: first match. The iOS 27 runtime
    /// reports a screen as a `CollectionView`, `ScrollView` or `Other` depending on its content, so an
    /// `otherElements["screen_…"]` lookup misses it (#604); and it stamps a container's ID onto
    /// children without their own, so a plain `[id]` subscript finds several and fails (#610).
    /// Use it to ask whether a screen, card or control is there, or to tap it. The match can be a
    /// stamped child rather than the container, so don't read a container's `staticTexts` or frame
    /// from it: use `texts(carrying:)` for a card's content, or an element-type query.
    func byID(_ identifier: String) -> XCUIElement {
        descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// The non-empty static texts inside the container with this ID. iOS 27 stamps the container's ID
    /// onto them, so this finds a card's real content whichever element `byID` returned.
    func texts(carrying identifier: String) -> XCUIElementQuery {
        staticTexts.matching(identifier: identifier).matching(NSPredicate(format: "label != ''"))
    }

    /// The first text inside the container whose label matches the regular expression, or a
    /// non-existent element.
    func text(carrying identifier: String, matching pattern: String) -> XCUIElement {
        texts(carrying: identifier).matching(NSPredicate(format: "label MATCHES %@", pattern)).firstMatch
    }
}

extension XCUIElementQuery {
    /// True when nothing matches. `count == 0` is rejected by SwiftLint's `empty_count` rule, and
    /// `isEmpty` is not a member of `XCUIElementQuery`, so a stock name could clash with a later SDK.
    var hasNoMatches: Bool { !element(boundBy: 0).exists }
}
