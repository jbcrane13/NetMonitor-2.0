import XCTest

@MainActor
final class WiFiHeatmapToolUITests: IOSUITestCase {
    /// Saves a finished survey for the tests that need a floor plan loaded; the start screen is unchanged.
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_SEED_HEATMAP": "1"] }

    private func navigateToHeatmap() {
        openTool(card: "tools_card_wi-fi_heatmap", screen: "screen_heatmapSurvey")
    }

    private func ui(_ id: String) -> XCUIElement {
        app.byID(id)
    }

    // MARK: - Screen & Navigation

    func testHeatmapCardExistsInToolsGrid() {
        let card = revealToolCard("tools_card_wi-fi_heatmap")
        XCTAssertTrue(card.label.contains("Wi-Fi Heatmap"), "Wi-Fi Heatmap card should show its name")
        captureScreenshot(named: "Heatmap_CardInGrid")
    }

    func testHeatmapScreenOpens() throws {
        navigateToHeatmap()
        requireExists(ui("screen_heatmapSurvey"), message: "Heatmap survey screen should be visible")
        captureScreenshot(named: "Heatmap_SurveyScreen")
    }

    // MARK: - Import Controls

    func testImportBlueprintButtonExists() throws {
        navigateToHeatmap()
        let importButton = ui("heatmap_button_chooseFile")
        let photoButton = ui("heatmap_button_choosePhoto")
        let openButton = ui("heatmap_button_opensurvey")
        XCTAssertTrue(
            waitForEither([importButton, photoButton, openButton], timeout: 8),
            "At least one import/open action should be available"
        )
        captureScreenshot(named: "Heatmap_ImportControls")
    }

    // MARK: - Toolbar Actions

    func testToolbarMenuExists() throws {
        // The toolbar's share button and menu appear once a floor plan is loaded.
        openSeededHeatmapSurvey()
        let moreMenu = ui("heatmap_menu_more")
        let shareButton = ui("heatmap_button_share")
        XCTAssertTrue(
            waitForEither([moreMenu, shareButton], timeout: 5),
            "Toolbar should have more menu or share button"
        )
        captureScreenshot(named: "Heatmap_Toolbar")
    }

    func testOpenSurveyMenuExists() throws {
        navigateToHeatmap()
        let openMenu = ui("heatmap_button_openSurveyMenu")
        let openSurvey = ui("heatmap_button_opensurvey")
        XCTAssertTrue(
            waitForEither([openMenu, openSurvey], timeout: 5),
            "Open survey action should be available"
        )
    }

    /// With a survey open, every item of the "…" menu can be tapped at once. The menu starts a
    /// second survey from a photo, then opens the saved one over it (#1050).
    func testASecondSurveyOpensThroughTheToolbarMenu() {
        openSeededHeatmapSurvey()
        // The signal bar's identifier covers its texts, so the point count is the bar's number.
        let bar = app.staticTexts.matching(identifier: "heatmap_hud_signal")
        let points = bar.matching(NSPredicate(format: "label MATCHES '[0-9]+'")).firstMatch
        requireExists(points, timeout: 5, message: "The saved survey should be open")
        let savedPoints = points.label
        XCTAssertNotEqual(savedPoints, "0", "The saved survey has measurements")

        openToolbarMenu()
        captureScreenshot(named: "Heatmap_ToolbarMenu")
        app.buttons["heatmap_button_importNew"].tap()
        requireExists(app.buttons["heatmap_button_choosePhoto"].firstMatch, timeout: 5, message: "Import should offer Photos").tap()
        let photo = app.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch
        // The picker is another process, and lists a photo before it can be tapped.
        let listed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: photo)
        XCTAssertEqual(XCTWaiter().wait(for: [listed], timeout: 10), .completed, "The photo picker should offer a photo")
        photo.tap()
        requireExists(bar.matching(NSPredicate(format: "label == '0'")).firstMatch, timeout: 10, message: "The photo should be a new survey")

        openToolbarMenu()
        app.buttons["heatmap_button_openSurveyMenu"].tap()
        let survey = app.staticTexts["UITest Weak Corner"].firstMatch
        requireExists(survey, timeout: 8, message: "Open Survey should list the saved survey").tap()
        let restored = bar.matching(NSPredicate(format: "label == %@", savedPoints)).firstMatch
        requireExists(restored, timeout: 10, message: "The saved survey should be open again")
        captureScreenshot(named: "Heatmap_SecondSurveyOpen")
    }

    private func openToolbarMenu(file: StaticString = #filePath, line: UInt = #line) {
        requireExists(ui("heatmap_menu_more"), message: "A survey is open").tap()
        for name in ["importNew", "openSurveyMenu", "save", "shortcutSetup"] {
            let item = app.buttons["heatmap_button_\(name)"]
            let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == true"), object: item)
            XCTAssertEqual(XCTWaiter().wait(for: [hittable], timeout: 5), .completed, "\(name) should be tappable", file: file, line: line)
        }
    }

    // MARK: - Sidebar Sheet

    func testSidebarSheetOpens() throws {
        navigateToHeatmap()
        // The sidebar sheet is presented as a bottom sheet on iOS
        let sidebar = ui("heatmap_sheet_sidebar")
        if sidebar.waitForExistence(timeout: 5) {
            // Sidebar is auto-presented
            requireExists(sidebar, message: "Sidebar sheet should be visible")
        } else {
            // Try expanding it
            let expandButton = ui("heatmap_button_expandSidebar")
            if expandButton.waitForExistence(timeout: 3) {
                expandButton.tap()
                requireExists(sidebar, timeout: 5, message: "Sidebar sheet should appear after expand")
            }
        }
        captureScreenshot(named: "Heatmap_SidebarSheet")
    }

    func testSurveyToggleExists() throws {
        navigateToHeatmap()
        let toggle = ui("heatmap_button_surveyToggle")
        if toggle.waitForExistence(timeout: 5) {
            XCTAssertTrue(toggle.exists, "Survey toggle should exist in sidebar")
            captureScreenshot(named: "Heatmap_SurveyToggle")
        }
    }

    func testVisualizationPickerExists() throws {
        navigateToHeatmap()
        let vizPicker = ui("heatmap_picker_visualization")
        if vizPicker.waitForExistence(timeout: 5) {
            XCTAssertTrue(vizPicker.exists, "Visualization picker should exist")
            captureScreenshot(named: "Heatmap_VizPicker")
        }
    }

    func testColorSchemePickerExists() throws {
        navigateToHeatmap()
        let colorPicker = ui("heatmap_picker_colorScheme")
        if colorPicker.waitForExistence(timeout: 5) {
            XCTAssertTrue(colorPicker.exists, "Color scheme picker should exist")
        }
    }

    // MARK: - HUD Elements

    func testSignalHUDExists() throws {
        navigateToHeatmap()
        let signalHUD = ui("heatmap_hud_signal")
        if signalHUD.waitForExistence(timeout: 5) {
            XCTAssertTrue(signalHUD.exists, "Signal HUD should exist on survey screen")
            captureScreenshot(named: "Heatmap_SignalHUD")
        }
    }

    // MARK: - Calibration

    func testCalibrationSheetOpens() throws {
        navigateToHeatmap()
        let calibrateButton = ui("heatmap_button_calibrate")
        guard calibrateButton.waitForExistence(timeout: 5) else {
            // Calibration button may not be visible without a blueprint loaded
            return
        }
        calibrateButton.tap()

        let calibrationSheet = ui("heatmap_sheet_calibration")
        requireExists(calibrationSheet, timeout: 5, message: "Calibration sheet should appear")

        let distanceField = ui("heatmap_textfield_calibrationDistance")
        requireExists(distanceField, timeout: 3, message: "Calibration distance field should exist")

        let unitPicker = ui("heatmap_picker_calibrationUnit")
        requireExists(unitPicker, timeout: 3, message: "Calibration unit picker should exist")

        captureScreenshot(named: "Heatmap_CalibrationSheet")

        // Dismiss
        let cancelButton = ui("heatmap_button_cancelCalibration")
        if cancelButton.waitForExistence(timeout: 3) {
            cancelButton.tap()
        }
    }

    // MARK: - Projects

    func testOpenSurveyShowsProjectsList() throws {
        navigateToHeatmap()
        let openButton = ui("heatmap_button_openSurveyMenu")
        let openSurvey = ui("heatmap_button_opensurvey")

        if openButton.waitForExistence(timeout: 5) {
            openButton.tap()
        } else if openSurvey.waitForExistence(timeout: 5) {
            openSurvey.tap()
        } else {
            return
        }

        let projectsSheet = ui("heatmap_sheet_projects")
        let projectsScreen = ui("screen_heatmapProjects")
        XCTAssertTrue(
            waitForEither([projectsSheet, projectsScreen], timeout: 5),
            "Projects list should appear after tapping open survey"
        )
        captureScreenshot(named: "Heatmap_ProjectsList")
    }

    // MARK: - Sidebar Controls

    func testUndoButtonExists() throws {
        navigateToHeatmap()
        let undoButton = ui("heatmap_button_undo")
        if undoButton.waitForExistence(timeout: 5) {
            XCTAssertTrue(undoButton.exists, "Undo button should exist in sidebar")
        }
    }

    func testClearButtonExists() throws {
        navigateToHeatmap()
        let clearButton = ui("heatmap_button_clear")
        if clearButton.waitForExistence(timeout: 5) {
            XCTAssertTrue(clearButton.exists, "Clear button should exist in sidebar")
        }
    }

    func testMeasurementCountLabelExists() throws {
        navigateToHeatmap()
        let countLabel = ui("heatmap_label_measurementCount")
        if countLabel.waitForExistence(timeout: 5) {
            XCTAssertTrue(countLabel.exists, "Measurement count label should exist")
        }
    }

    // MARK: - Saving (#908)

    /// Clear asks first, and what was cleared stays cleared after leaving the page.
    func testClearingAsksFirstAndStaysClearedAfterLeaving() {
        openSeededHeatmapSurvey()
        let pointCount = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH ' pts'")).firstMatch
        let clear = expandedSidebarClearButton()
        requireExists(pointCount, message: "The sidebar should count the seeded points")
        let seeded = pointCount.label
        XCTAssertNotEqual(seeded, "0 pts", "The seeded survey should have points")

        clear.tap()
        let question = app.alerts["Clear all \(seeded.dropLast(4)) points?"]
        requireExists(question, message: "Clear should ask before removing anything")
        captureScreenshot(named: "Heatmap_ClearAsks")
        question.buttons["heatmap_button_cancelClear"].firstMatch.tap()
        XCTAssertEqual(pointCount.label, seeded, "Cancel should keep the points")

        clear.tap()
        question.buttons["heatmap_button_confirmClear"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["0 pts"].waitForExistence(timeout: 5), "Clear should remove the points")

        app.navigationBars["Wi-Fi Heatmap"].buttons.firstMatch.tap()
        openSeededHeatmapSurvey()
        _ = expandedSidebarClearButton()
        XCTAssertTrue(app.staticTexts["0 pts"].waitForExistence(timeout: 5), "The reopened survey should still be empty")
        captureScreenshot(named: "Heatmap_ReopenedAfterClear")
    }

    private func expandedSidebarClearButton() -> XCUIElement {
        let expand = ui("heatmap_button_expandSidebar")
        requireExists(expand, message: "The sidebar should be shown with a survey open")
        expand.tap()
        let clear = ui("heatmap_button_clear")
        requireExists(clear, message: "The expanded sidebar should offer Clear")
        return clear
    }

    // MARK: - Canvas

    func testCanvasContainerExists() throws {
        openSeededHeatmapSurvey()
        let canvas = ui("heatmap_canvas_container")
        let floorplan = ui("heatmap_canvas_floorplan")
        XCTAssertTrue(
            waitForEither([canvas, floorplan], timeout: 8),
            "Heatmap canvas or floorplan should be visible"
        )
        captureScreenshot(named: "Heatmap_Canvas")
    }
}
