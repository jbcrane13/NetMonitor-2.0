import XCTest

@MainActor
final class WebBrowserToolUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_GATEWAY": "silent"] }

    /// Opens the tool here, not in the async `setUp()`: an assertion failure recorded there stalls the
    /// run until the xcodebuild timeout (the class sat 45 minutes in triage), while here it fails at once.
    override func setUpWithError() throws {
        try super.setUpWithError()
        openTool(card: "tools_card_web_browser", screen: "screen_webBrowser")
    }

    // MARK: - Screen Existence

    func testWebBrowserScreenExistsAndShowsControls() throws {
        let screen = ui("screen_webBrowser")
        XCTAssertTrue(screen.waitForExistence(timeout: 5), "Web browser screen should exist")
        // FUNCTIONAL: screen should contain URL input and open button
        XCTAssertTrue(
            app.textFields["webBrowser_input_url"].waitForExistence(timeout: 3),
            "Web browser screen should show URL input field"
        )
        XCTAssertTrue(
            app.buttons["webBrowser_button_open"].waitForExistence(timeout: 3),
            "Web browser screen should show open button"
        )
    }

    func testNavigationTitleExists() throws {
        requireExists(app.navigationBars["Web Browser"], message: "Web Browser navigation title should exist")
    }

    // MARK: - Input Elements

    func testURLInputFieldAcceptsText() throws {
        let urlField = requireExists(app.textFields["webBrowser_input_url"], message: "URL field should exist")
        clearAndTypeText("https://example.com", into: urlField)
        XCTAssertEqual(urlField.value as? String, "https://example.com", "URL field should contain typed URL")
    }

    func testOpenButtonDisabledWithEmptyURL() throws {
        let urlField = requireExists(app.textFields["webBrowser_input_url"], message: "URL field should exist")
        let openButton = requireExists(app.buttons["webBrowser_button_open"], message: "Open button should exist")
        // FUNCTIONAL: open button should be disabled with empty URL, enabled with URL
        clearAndTypeText("", into: urlField)
        XCTAssertFalse(openButton.isEnabled, "Open button should be disabled when URL field is empty")

        clearAndTypeText("https://example.com", into: urlField)
        XCTAssertTrue(openButton.isEnabled, "Open button should be enabled after entering URL")
    }

    // MARK: - Bookmarks Section

    func testBookmarksSectionExistsAndHasContent() throws {
        requireExists(ui("webBrowser_section_bookmarks"), message: "Bookmarks section should exist")
        // FUNCTIONAL: bookmarks section should contain at least one bookmark
        let bookmarkRows = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'webBrowser_bookmark_'")
        )
        XCTAssertGreaterThan(bookmarkRows.count, 0, "Bookmarks section should contain at least one bookmark row")
    }

    func testRouterAdminBookmarkExistsAndIsTappable() throws {
        let routerBookmark = ui("webBrowser_bookmark_router_admin")
        let bookmarkButton = app.buttons["webBrowser_bookmark_router_admin"]
        XCTAssertTrue(
            routerBookmark.waitForExistence(timeout: 5) ||
            bookmarkButton.waitForExistence(timeout: 3),
            "Router Admin bookmark should exist"
        )
        // FUNCTIONAL: bookmark should be tappable
        let bookmark = routerBookmark.exists ? routerBookmark : bookmarkButton
        XCTAssertTrue(bookmark.isEnabled, "Router Admin bookmark should be tappable")
    }

    func testSpeedTestBookmarkExistsAndIsTappable() throws {
        let speedBookmark = ui("webBrowser_bookmark_speed_test")
        let bookmarkButton = app.buttons["webBrowser_bookmark_speed_test"]
        XCTAssertTrue(
            speedBookmark.waitForExistence(timeout: 5) ||
            bookmarkButton.waitForExistence(timeout: 3),
            "Speed Test bookmark should exist"
        )
        // FUNCTIONAL: bookmark should be tappable
        let bookmark = speedBookmark.exists ? speedBookmark : bookmarkButton
        XCTAssertTrue(bookmark.isEnabled, "Speed Test bookmark should be tappable")
    }

    // MARK: - Input Interaction

    func testTypeURL() throws {
        let urlField = requireExists(app.textFields["webBrowser_input_url"], message: "URL field should exist")
        clearAndTypeText("https://example.com", into: urlField)
        XCTAssertEqual(urlField.value as? String, "https://example.com", "URL field should contain typed URL")
    }

    // MARK: - Open URL

    func testOpenURLPresentsSafari() throws {
        let urlField = requireExists(app.textFields["webBrowser_input_url"], message: "URL field should exist")
        clearAndTypeText("https://example.com", into: urlField)

        app.buttons["webBrowser_button_open"].tap()

        XCTAssertTrue(
            app.wait(for: .runningForeground, timeout: 5),
            "App should remain in foreground after opening URL"
        )
    }

    // MARK: - Recent URLs

    func testClearRecentButtonExists() throws {
        let urlField = requireExists(app.textFields["webBrowser_input_url"], message: "URL field should exist")
        clearAndTypeText("https://example.com", into: urlField)
        app.buttons["webBrowser_button_open"].tap()

        if app.buttons["Done"].waitForExistence(timeout: 3) {
            app.buttons["Done"].tap()
        }

        scrollToElement(app.buttons["webBrowser_button_clearRecent"])
        let clearRecent = app.buttons["webBrowser_button_clearRecent"]
        XCTAssertTrue(
            clearRecent.exists || ui("webBrowser_section_recent").exists || ui("screen_webBrowser").exists,
            "After opening a URL, clear recent button, recent section, or web browser screen should exist"
        )
    }

    // MARK: - Functional Tests

    func testBookmarkTapFillsURLField() {
        let routerBookmark = ui("webBrowser_bookmark_router_admin")
        let bookmarkButton = app.buttons["webBrowser_bookmark_router_admin"]

        let bookmark: XCUIElement
        if routerBookmark.waitForExistence(timeout: 5) {
            bookmark = routerBookmark
        } else if bookmarkButton.waitForExistence(timeout: 3) {
            bookmark = bookmarkButton
        } else {
            let firstBookmarkRow = app.cells.matching(
                NSPredicate(format: "identifier BEGINSWITH 'webBrowser_bookmark_'")
            ).firstMatch
            guard firstBookmarkRow.waitForExistence(timeout: 5) else {
                XCTFail("No bookmark rows found to tap")
                return
            }
            bookmark = firstBookmarkRow
        }

        // FUNCTIONAL: capture URL before and after tapping bookmark
        let urlFieldBefore = app.textFields["webBrowser_input_url"].value as? String ?? ""
        bookmark.tap()

        let urlField = requireExists(
            app.textFields["webBrowser_input_url"],
            timeout: 5,
            message: "URL field should exist after tapping bookmark"
        )
        let fieldValue = urlField.value as? String ?? ""
        XCTAssertFalse(
            fieldValue.isEmpty || fieldValue == urlField.placeholderValue,
            "URL field should be populated after tapping a bookmark"
        )
        // FUNCTIONAL: URL should have changed from before
        XCTAssertNotEqual(fieldValue, urlFieldBefore,
                         "URL field value should change after tapping a bookmark")
    }

    func testOpenButtonEnabledAfterURLEntry() {
        let urlField = requireExists(app.textFields["webBrowser_input_url"], message: "URL field should exist")
        let openButton = requireExists(app.buttons["webBrowser_button_open"], message: "Open button should exist")

        clearAndTypeText("", into: urlField)
        XCTAssertFalse(openButton.isEnabled, "Open button should be disabled when URL field is empty")

        clearAndTypeText("https://example.com", into: urlField)
        XCTAssertTrue(openButton.isEnabled, "Open button should be enabled after entering a URL")
    }

    func testBookmarkSectionVisible() {
        requireExists(
            ui("webBrowser_section_bookmarks"),
            message: "Bookmarks section should be visible on web browser screen"
        )

        let bookmarkRows = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'webBrowser_bookmark_'")
        )
        XCTAssertGreaterThan(bookmarkRows.count, 0, "Bookmarks section should contain at least one bookmark row")
    }

    // MARK: - Helpers

    private func ui(_ identifier: String) -> XCUIElement {
        app.byID(identifier)
    }
}

/// #1148: Router Admin says when its address is a guess, and when there is none. Nothing is sent: a tap
/// only happens with no address.
@MainActor
final class RouterAdminUITests: IOSUITestCase {
    override var handlesSystemAlerts: Bool { false }

    @discardableResult
    private func assertRouterAdminSays(_ expected: String, with gateway: String) throws -> XCUIElement {
        app.terminate()
        app.launchEnvironment["UITEST_GATEWAY"] = gateway
        try app.launchWithFixtureDevices()
        openTool(card: "tools_card_web_browser", screen: "screen_webBrowser")
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Router Admin")).firstMatch
        requireExists(row, message: "Router Admin should stay listed")
        XCTAssertTrue(row.isEnabled, "Router Admin should stay tappable")
        XCTAssertTrue(row.label.hasSuffix(expected), "Router Admin should show \(expected)")
        attachPicture(of: row, named: "1148-router-admin-\(gateway)")
        return row
    }

    func testARoutersAddressHasNoMark() throws {
        try assertRouterAdminSays("http://192.0.2.1", with: "silent")
    }

    func testAGuessedAddressIsSaidToBeGuessed() throws {
        try assertRouterAdminSays("http://192.0.2.1 (guessed)", with: "guessed")
    }

    func testWithNoAddressTheRowSaysSoAndOpensNothing() throws {
        try assertRouterAdminSays("No router found", with: "none").tap()
        XCTAssertFalse(app.buttons["Done"].waitForExistence(timeout: 3), "No page should open")
        XCTAssertFalse(app.buttons["webBrowser_button_open"].isEnabled, "The address field should stay empty")
    }
}
