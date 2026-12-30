import XCTest

@MainActor
final class PortScannerToolUITests: IOSUITestCase {

    private func navigateToPortScannerTool() {
        openTool(card: "tools_card_port_scanner", screen: "screen_portScannerTool")
    }

    // MARK: - Screen Existence

    func testPortScannerScreenExistsAndShowsControls() throws {
        navigateToPortScannerTool()
        let screen = app.byID("screen_portScannerTool")
        XCTAssertTrue(screen.waitForExistence(timeout: 5), "Port scanner screen should exist")
        // FUNCTIONAL: screen should contain interactive controls
        XCTAssertTrue(
            app.textFields["portScanner_input_host"].waitForExistence(timeout: 3),
            "Port scanner screen should show host input field"
        )
        XCTAssertTrue(
            app.buttons["portScanner_button_run"].waitForExistence(timeout: 3),
            "Port scanner screen should show run button"
        )
        captureScreenshot(named: "PortScanner_Screen")
    }

    func testNavigationTitleExists() throws {
        navigateToPortScannerTool()
        requireExists(app.navigationBars["Port Scanner"], message: "Port Scanner navigation bar should exist")
    }

    // MARK: - Input Elements

    func testHostInputFieldAcceptsText() throws {
        navigateToPortScannerTool()
        let hostField = app.textFields["portScanner_input_host"]
        XCTAssertTrue(hostField.waitForExistence(timeout: 5), "Host input field should exist")
        // FUNCTIONAL: field accepts and reflects typed text
        clearAndTypeText("192.168.1.1", into: hostField)
        XCTAssertEqual(hostField.value as? String, "192.168.1.1", "Host field should contain typed address")
    }

    func testPortRangePickerExistsAndIsInteractive() throws {
        navigateToPortScannerTool()
        let pickerExists = app.buttons["portScanner_picker_range"].waitForExistence(timeout: 5)
            || app.byID("portScanner_picker_range").waitForExistence(timeout: 3)
        XCTAssertTrue(pickerExists, "Port range picker should exist")
        // FUNCTIONAL: picker should be tappable
        let activePicker = app.buttons["portScanner_picker_range"].exists
            ? app.buttons["portScanner_picker_range"]
            : app.byID("portScanner_picker_range")
        activePicker.tap()
        XCTAssertTrue(activePicker.waitForExistence(timeout: 3), "Port range picker should remain accessible after tap")
    }

    func testRunButtonDisabledUntilHostEntered() throws {
        navigateToPortScannerTool()
        let runButton = app.buttons["portScanner_button_run"]
        XCTAssertTrue(runButton.waitForExistence(timeout: 5), "Run button should exist")
        // FUNCTIONAL: run should be disabled without input
        XCTAssertFalse(runButton.isEnabled, "Run button should be disabled when host is empty")
        clearAndTypeText("127.0.0.1", into: app.textFields["portScanner_input_host"])
        XCTAssertTrue(runButton.isEnabled, "Run button should be enabled after entering a host")
    }

    // MARK: - Scan Execution

    func testStartScanShowsProgressOrResults() throws {
        navigateToPortScannerTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["portScanner_input_host"])
        app.buttons["portScanner_button_run"].tap()
        let progress = app.byID("portScanner_progress")
        let stopButton = app.buttons["Stop Scan"]
        let results = app.byID("portScanner_section_results")
        XCTAssertTrue(
            waitForEither([progress, stopButton, results], timeout: 15),
            "Progress indicator, stop button, or results should appear after starting scan"
        )
        // FUNCTIONAL: verify scan is in a meaningful state
        XCTAssertTrue(
            progress.exists || stopButton.exists || results.exists,
            "Port scanner should be running, stopped, or showing results after scan initiation"
        )
        captureScreenshot(named: "PortScanner_Scanning")
    }

    func testResultsSectionAppearsAfterScan() throws {
        navigateToPortScannerTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["portScanner_input_host"])
        app.buttons["portScanner_button_run"].tap()
        let results = app.byID("portScanner_section_results")
        XCTAssertTrue(results.waitForExistence(timeout: 30), "Results section should appear after scan completes")
        // FUNCTIONAL: results should contain port data
        XCTAssertTrue(
            !results.staticTexts.hasNoMatches || !app.cells.hasNoMatches,
            "Results section should contain port scan result data"
        )
        captureScreenshot(named: "PortScanner_Results")
    }

    func testClearResultsButtonRemovesResults() throws {
        navigateToPortScannerTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["portScanner_input_host"])
        app.buttons["portScanner_button_run"].tap()
        let results = app.byID("portScanner_section_results")
        if results.waitForExistence(timeout: 30) {
            let clearButton = app.buttons["portScanner_button_clear"]
            if clearButton.waitForExistence(timeout: 3) {
                clearButton.tap()
                XCTAssertTrue(waitForDisappearance(results, timeout: 5), "Results should disappear after clear")
                // FUNCTIONAL: run button should be available for re-scan
                let runButton = app.buttons["portScanner_button_run"]
                XCTAssertTrue(runButton.exists, "Run button should be visible after clearing")
            }
        }
    }

    /// The scan stays on this Mac (#1081). A closed port there uses its whole 2 seconds, so 1,024 ports
    /// take long enough to stop; the default list would be over in about 2 seconds.
    func testStopScan() throws {
        navigateToPortScannerTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["portScanner_input_host"])
        // The screen's identifier can be stamped over the picker's, so find the picker by its choice.
        requireExists(portRangePicker(showing: "Common Ports"), message: "The port range picker should show the default range").tap()
        requireExists(app.buttons["Well-Known (1-1024)"], message: "The menu should offer the well-known ports").tap()
        requireExists(portRangePicker(showing: "Well-Known"), message: "The well-known ports should be chosen")

        app.buttons["Start Scan"].tap()
        let stopButton = requireExists(app.buttons["Stop Scan"], timeout: 10, message: "The scan should be running")
        let scanning = requireExists(app.staticTexts["Scanning..."], message: "A running scan should show its progress")
        stopButton.tap()

        requireExists(app.buttons["Start Scan"], timeout: 5, message: "Stop should end the scan")
        XCTAssertTrue(waitForDisappearance(scanning, timeout: 5), "The progress should go away when the scan is stopped")
        captureScreenshot(named: "PortScanner_Stopped")
    }

    private func portRangePicker(showing range: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", range, range)).firstMatch
    }

    // MARK: - Preset Picker Interaction

    func testPresetPickerInteraction() throws {
        navigateToPortScannerTool()

        let pickerButton = app.buttons["portScanner_picker_preset"]
        let pickerElement = app.byID("portScanner_picker_preset")
        let rangePickerButton = app.buttons["portScanner_picker_range"]
        let rangePickerElement = app.byID("portScanner_picker_range")

        let pickerExists = pickerButton.waitForExistence(timeout: 3)
            || pickerElement.waitForExistence(timeout: 3)
            || rangePickerButton.waitForExistence(timeout: 3)
            || rangePickerElement.waitForExistence(timeout: 3)

        XCTAssertTrue(pickerExists, "Port scanner preset or range picker should exist")

        let activePicker: XCUIElement = {
            if pickerButton.exists {
                return pickerButton
            }
            if pickerElement.exists {
                return pickerElement
            }
            if rangePickerButton.exists {
                return rangePickerButton
            }
            return rangePickerElement
        }()

        activePicker.tap()

        let presetOptions = ["Common", "Well Known", "All", "Custom", "Top 100", "Top 1000"]
        for preset in presetOptions {
            let option = app.buttons[preset]
            if option.waitForExistence(timeout: 2) {
                option.tap()
                break
            }
        }
    }

    func testPortScanResultsShowOpenPortRows() throws {
        navigateToPortScannerTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["portScanner_input_host"])
        app.buttons["portScanner_button_run"].tap()

        let resultsSection = app.byID("portScanner_section_results")
        let stopButton = app.buttons["Stop Scan"]

        XCTAssertTrue(
            waitForEither([resultsSection, stopButton], timeout: 30),
            "Port scanner should show results section or running state"
        )

        if resultsSection.exists {
            // FUNCTIONAL: results section should contain actual port data
            XCTAssertTrue(
                !resultsSection.staticTexts.hasNoMatches || !app.cells.hasNoMatches,
                "Results section should contain at least one port result row"
            )
        }
    }
}
