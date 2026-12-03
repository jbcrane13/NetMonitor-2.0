import XCTest

@MainActor
class IOSUITestCase: XCTestCase {
    var app: XCUIApplication!

    /// Extra launch-environment entries applied before `app.launch()`.
    /// Override in a subclass that needs a special app configuration for
    /// one test file (e.g. a deterministic device fixture) instead of
    /// duplicating this class's `setUp()`.
    var additionalLaunchEnvironment: [String: String] { [:] }

    /// Extra launch arguments, after `--uitesting --uitesting-reset`.
    var additionalLaunchArguments: [String] { [] }

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        addUIInterruptionMonitor(withDescription: "System Alerts") { alert in
            let preferredButtons = [
                "Don't Allow", "Don't Allow", "Not Now", "Cancel", "OK", "Allow While Using App", "Allow"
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
        app.launchArguments += ["--uitesting", "--uitesting-reset"] + additionalLaunchArguments
        app.launchEnvironment["UITEST_MODE"] = "1"
        app.launchEnvironment["XCUITest"] = "1"
        for (key, value) in additionalLaunchEnvironment {
            app.launchEnvironment[key] = value
        }
        app.launch()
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

    /// Opens the Map's networks menu and taps Add Network once the menu has finished appearing: a tap
    /// while the menu animates in can be lost, leaving the menu open and no sheet.
    func openAddNetworkSheetFromMap(file: StaticString = #filePath, line: UInt = #line) {
        app.tabBars.buttons["Map"].tap()
        let menu = app.buttons["networkMap_menu_networks"]
        XCTAssertTrue(menu.waitForExistence(timeout: 8), "Networks menu should exist", file: file, line: line)
        menu.tap()
        let item = app.buttons["networkMap_button_addNetwork"]
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: item)
        let shown = XCTWaiter().wait(for: [hittable], timeout: 5)
        XCTAssertEqual(shown, .completed, "Add Network should be in the networks menu", file: file, line: line)
        item.tap()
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

    /// Selects the Tools tab and scrolls the grid until the card lies wholly between the navigation bar and
    /// the tab bar, failing the test if it never does. The grid is lazy, so a card off screen doesn't
    /// exist until it scrolls into view, and a flick's distance changes between runtimes (about 50 pt on
    /// iOS 26, 500 pt on iOS 27.2) and can carry a card under a bar. So this drags 250 pt at a time,
    /// without momentum, towards the card: down the grid while it's missing or below, back up once it's
    /// above. A missing card is looked for further down first; when a drag no longer moves the grid
    /// (an end), the search turns round.
    @discardableResult
    func revealToolCard(_ cardID: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let toolsTab = app.tabBars.buttons["Tools"]
        XCTAssertTrue(toolsTab.waitForExistence(timeout: 5), "Tools tab should exist", file: file, line: line)
        toolsTab.tap()
        let grid = app.scrollViews.matching(identifier: "screen_tools").firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: 8), "Tools screen should appear", file: file, line: line)

        let card = toolCard(cardID)
        let anyCard = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tools_card_'"))
        var searchUp = false
        for _ in 0..<24 {
            let top = app.navigationBars.firstMatch.frame.maxY
            let bottom = app.tabBars.firstMatch.frame.minY
            let isAbove = card.exists && card.frame.minY < top
            if card.exists, !isAbove, card.frame.maxY <= bottom, card.isHittable {
                return card
            }
            // Finger moves up to go down the grid, and down to go back up.
            let goUp = card.exists ? isAbove : searchUp
            let marker = anyCard.firstMatch
            let before = marker.exists ? "\(marker.identifier)@\(marker.frame.minY)" : ""
            let middle = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let from = middle.withOffset(CGVector(dx: 0, dy: goUp ? -125 : 125))
            let to = middle.withOffset(CGVector(dx: 0, dy: goUp ? 125 : -125))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
            let after = marker.exists ? "\(marker.identifier)@\(marker.frame.minY)" : ""
            if !card.exists, before == after {
                searchUp.toggle()
            }
        }
        let position = card.exists ? "at \(card.frame)" : "not rendered"
        XCTFail("\(cardID) should be visible in the Tools grid (\(position))", file: file, line: line)
        return card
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

extension XCUIApplication {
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
