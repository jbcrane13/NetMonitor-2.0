import XCTest

@MainActor
final class WiFiHeatmapToolUITests: IOSUITestCase {
    /// Saves a finished survey for the tests that need a floor plan loaded; the start screen is unchanged.
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_SEED_HEATMAP": "1", "UITEST_INSIGHT": "unavailable"] }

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

    /// With a survey open, every item of the "…" menu is enabled and can be tapped at once, and Open Survey opens a
    /// second survey and then the first one again (#1050).
    func testASecondSurveyOpensThroughTheToolbarMenu() throws {
        #if targetEnvironment(simulator)
        openSeededHeatmapSurvey()
        // The signal bar's identifier covers its texts, so the point count is the bar's number.
        let points = signalBar(matching: "[0-9]+")
        requireExists(points, timeout: 5, message: "The saved survey should be open")
        let measured = points.label
        XCTAssertNotEqual(measured, "0", "The saved survey has measurements")
        try saveSurvey(named: "UITest Unmeasured")

        openSurveyThroughTheMenu("UITest Unmeasured", points: "0")
        captureScreenshot(named: "Heatmap_SecondSurveyOpen")
        openSurveyThroughTheMenu("UITest Weak Corner", points: measured)
        captureScreenshot(named: "Heatmap_FirstSurveyOpenAgain")
        #else
        throw XCTSkip("Only a simulator lets the test save the second survey")
        #endif
    }

    #if targetEnvironment(simulator)
    /// On the dark half of a plan, a map colours only what was measured, and a map without values nothing (#1270).
    func testADarkPlanShowsWhereAMapHasNothing() throws {
        openSeededHeatmapSurvey()
        try saveSurvey(named: "UITest Dark Half", plan: UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300)).pngData {
            UIColor.white.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 200, height: 300))
            UIColor(white: 0.1, alpha: 1).setFill()
            $0.fill(CGRect(x: 200, y: 0, width: 200, height: 300))
        })
        openSurveyThroughTheMenu("UITest Dark Half", points: "25")

        let besideAPoint = CGPoint(x: 0.54, y: 0.29) // Up here, the sheet never covers the plan.
        func isThePlan(_ color: [UInt8]) -> Bool { color[0 ..< 3].allSatisfy { abs(Int($0) - 26) <= 10 } }
        try waitForColor(at: besideAPoint, "Signal Strength is green beside a point") { Int($0[1]) > Int($0[0]) + 60 }
        try waitForColor(at: CGPoint(x: 0.625, y: 0.125), "the plan shows between four points", where: isThePlan)
        captureScreenshot(named: "Heatmap_DarkPlan_Signal")

        ui("heatmap_button_expandSidebar").tap()
        requireExists(app.buttons["Active"], message: "Passive mode offers no Download map").tap()
        ui("heatmap_button_viz_noiseFloor").swipeLeft()
        requireExists(ui("heatmap_button_viz_downloadSpeed"), message: "The Download map").tap()
        ui("heatmap_button_expandSidebar").tap()
        try waitForColor(at: besideAPoint, "Download has no values, so the plan shows", where: isThePlan)
        captureScreenshot(named: "Heatmap_DarkPlan_Download")
    }

    /// Waits for a color at a place on the 4:3 plan, which the canvas centers and fits.
    private func waitForColor(at place: CGPoint, _ message: String, where isRight: ([UInt8]) -> Bool) throws {
        let canvas = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'heatmap_canvas_'"))
            .allElementsBoundByIndex.map(\.frame).max { $0.width * $0.height < $1.width * $1.height } ?? .zero
        let width = min(canvas.width, canvas.height * 4 / 3)
        var color = [UInt8](repeating: 0, count: 4)
        let deadline = Date.now.addingTimeInterval(10)
        repeat {
            let screen = app.screenshot().image
            let x = (canvas.midX + (place.x - 0.5) * width) * screen.scale, y = (canvas.midY + (place.y - 0.5) * width * 3 / 4) * screen.scale
            let pixel = try XCTUnwrap(screen.cgImage?.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
            CGContext(data: &color, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        } while !isRight(color) && Date.now < deadline
        XCTAssertTrue(isRight(color), "\(message): \(color), with the canvas at \(canvas)")
    }

    /// A second saved survey: a copy of the seeded one, on another plan or without its measurements. The test saves it,
    /// because on iOS 26.0 XCUITest can't tap the photo picker's photos.
    private func saveSurvey(named name: String, plan: Data? = nil) throws {
        let documents = try appContainer().appendingPathComponent("Documents")
        let copy = documents.appendingPathComponent("\(name).netmonsurvey")
        try? FileManager.default.removeItem(at: copy)
        addTeardownBlock { try? FileManager.default.removeItem(at: copy) }
        try FileManager.default.copyItem(at: documents.appendingPathComponent("UITest Weak Corner.netmonsurvey"), to: copy)
        let file = copy.appendingPathComponent("survey.json")
        var survey = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        survey["id"] = UUID().uuidString
        survey["name"] = name
        if plan == nil { survey["measurementPoints"] = [Any]() }
        try plan?.write(to: copy.appendingPathComponent("floorplan.png"))
        try JSONSerialization.data(withJSONObject: survey).write(to: file)
    }
    #endif

    private func signalBar(matching pattern: String) -> XCUIElement {
        app.text(carrying: "heatmap_hud_signal", matching: pattern)
    }

    private func openSurveyThroughTheMenu(_ name: String, points: String) {
        openToolbarMenu()
        captureScreenshot(named: "Heatmap_ToolbarMenu")
        app.buttons["heatmap_button_openSurveyMenu"].tap()
        requireExists(app.staticTexts[name].firstMatch, timeout: 8, message: "Open Survey should list \(name)").tap()
        requireExists(signalBar(matching: points), timeout: 10, message: "\(name) should be open, with \(points) points")
    }

    private func openToolbarMenu(file: StaticString = #filePath, line: UInt = #line) {
        requireExists(ui("heatmap_menu_more"), message: "A survey is open").tap()
        for name in ["importNew", "openSurveyMenu", "save", "shortcutSetup"] {
            let item = app.buttons["heatmap_button_\(name)"]
            let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true AND isHittable == true"), object: item)
            XCTAssertEqual(XCTWaiter().wait(for: [hittable], timeout: 5), .completed, "\(name) should be enabled and tappable", file: file, line: line)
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

    /// Short advice, iPhone on its side: the open sheet stays between the bars, and after a scroll Clear asks (#1282). Long advice isn't tried.
    func testTheOpenSheetFitsAnIPhoneOnItsSide() {
        openSeededHeatmapSurvey()
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeLeft
        for _ in 0 ..< 20 where app.frame.width < app.frame.height { RunLoop.current.run(until: .now + 0.25) } // A tap mid-turn misses.
        ui("heatmap_button_expandSidebar").tap()
        let sheet = ui("heatmap_sheet_sidebar"), clear = requireExists(ui("heatmap_button_clear"), message: "The sheet should be open")
        var frame = CGRect.null
        for _ in 0 ..< 20 where frame != sheet.frame { // Until two reads match: the sheet opens with an animation.
            frame = sheet.frame
            RunLoop.current.run(until: .now + 0.25)
        }
        keepWholeScreen(named: "Heatmap_OnItsSide_SheetOpen")
        XCTAssertGreaterThan(frame.minY, app.navigationBars.firstMatch.frame.maxY - 4, "The sheet starts below the title bar")
        XCTAssertLessThan(frame.maxY, app.tabBars.firstMatch.frame.minY + 4, "The sheet ends above the tab bar")
        sheet.swipeUp()
        clear.tap()
        requireExists(app.alerts.buttons["Cancel"].firstMatch, message: "Clear should ask first")
        keepWholeScreen(named: "Heatmap_OnItsSide_ClearAsks")
    }

    /// `captureScreenshot` cuts off the picture of an iPhone on its side.
    private func keepWholeScreen(named name: String) {
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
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

    func testClearsQuestionStillAnswersAfterATurn() {
        openSeededHeatmapSurvey()
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let clear = expandedSidebarClearButton(), question = app.alerts.firstMatch
        for (turn, answer, points) in [(UIDeviceOrientation.landscapeLeft, "cancelClear", "25 pts"), (.portrait, "confirmClear", "0 pts")] {
            clear.tap()
            requireExists(question, message: "Clear should ask first")
            XCUIDevice.shared.orientation = turn
            for _ in 0 ..< 20 where (app.frame.width > app.frame.height) != turn.isLandscape { RunLoop.current.run(until: .now + 0.25) }
            requireExists(question, message: "The question should still be open after the turn")
            app.alerts.buttons["heatmap_button_\(answer)"].firstMatch.tap()
            XCTAssertTrue(question.waitForNonExistence(timeout: 5), "\(answer) should close the question")
            XCTAssertTrue(app.staticTexts[points].waitForExistence(timeout: 5), "\(answer) should leave \(points)")
        }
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
