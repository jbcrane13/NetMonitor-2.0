import XCTest

@MainActor
final class BonjourDiscoveryToolUITests: IOSUITestCase {

    private func navigateToBonjourTool() {
        openTool(card: "tools_card_bonjour", screen: "screen_bonjourTool")
    }

    // MARK: - Screen Existence

    func testBonjourScreenExistsAndShowsControls() throws {
        navigateToBonjourTool()
        let screen = app.byID("screen_bonjourTool")
        XCTAssertTrue(screen.waitForExistence(timeout: 5), "Bonjour screen should exist")
        // FUNCTIONAL: screen should contain run button
        XCTAssertTrue(
            app.buttons["bonjour_button_run"].waitForExistence(timeout: 3),
            "Bonjour screen should show run button"
        )
    }

    func testNavigationTitleExists() throws {
        navigateToBonjourTool()
        requireExists(app.navigationBars["Bonjour Discovery"], message: "Bonjour Discovery navigation bar should exist")
    }

    // MARK: - UI Elements

    func testRunButtonExistsAndIsEnabled() throws {
        navigateToBonjourTool()
        let runButton = app.buttons["bonjour_button_run"]
        XCTAssertTrue(runButton.waitForExistence(timeout: 5), "Run button should exist")
        // FUNCTIONAL: run button should be immediately tappable (no input required)
        XCTAssertTrue(runButton.isEnabled, "Run button should be enabled on Bonjour screen")
    }

    // MARK: - Discovery Execution

    func testStartDiscoveryProducesOutcome() throws {
        navigateToBonjourTool()
        startBonjourSearch()
        XCTAssertTrue(app.staticTexts["1 found"].exists, "The tool should count the one service")
        XCTAssertTrue(app.staticTexts["Printing"].exists, "The printer should be under Printing")
    }

    func testStopDiscoveryReturnsToIdleState() throws {
        navigateToBonjourTool()
        let printer = startBonjourSearch()
        stopBonjourSearch()
        XCTAssertTrue(printer.exists, "The printer should stay listed after Stop")
    }

    func testClearResultsButtonRemovesServices() throws {
        navigateToBonjourTool()
        let printer = startBonjourSearch()
        stopBonjourSearch()
        requireExists(app.buttons["bonjour_button_clear"], message: "Clear should show once there are results").tap()
        XCTAssertTrue(waitForDisappearance(printer, timeout: 5), "Clear should remove the printer")
    }

    // MARK: - Empty State

    func testEmptyStateAfterNoResults() throws {
        app.terminate()
        app.launchEnvironment["UITEST_NO_BONJOUR"] = "1"
        try app.launchWithFixtureDevices()
        navigateToBonjourTool()
        requireExists(app.buttons["bonjour_button_run"], message: "The Bonjour tool should have a run button").tap()
        requireExists(app.staticTexts["Discovering services..."], message: "The search should run")
        stopBonjourSearch()
        requireExists(app.staticTexts["No Services Found"], message: "The tool should say it found nothing")
        XCTAssertFalse(app.staticTexts["uitest-printer"].exists, "No service should be listed")
    }

    // MARK: - Filter

    func testBonjourFilterFieldIfPresent() throws {
        navigateToBonjourTool()

        let filterField = app.textFields["bonjour_input_filter"]
        let searchField = app.searchFields.firstMatch

        let filterExists = filterField.waitForExistence(timeout: 3) || searchField.waitForExistence(timeout: 3)
        guard filterExists else { return }

        let activeField: XCUIElement = filterField.exists ? filterField : searchField
        clearAndTypeText("http", into: activeField)

        // FUNCTIONAL: filter field should accept input and remain interactive
        XCTAssertTrue(
            activeField.waitForExistence(timeout: 3),
            "Filter field should remain interactive after typing"
        )
        let fieldValue = activeField.value as? String ?? ""
        XCTAssertTrue(fieldValue.contains("http"), "Filter field should contain the typed filter text")
    }
}
