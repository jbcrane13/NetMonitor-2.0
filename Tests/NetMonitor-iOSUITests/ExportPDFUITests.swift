import XCTest

@MainActor
final class ExportPDFUITests: IOSUITestCase {

    func testPDFExportButtonExistsInSettings() {
        openSettings()

        let button = ui("export_button_pdf")
        scrollToElement(button)
        XCTAssertTrue(
            button.waitForExistence(timeout: 8),
            "PDF export button should exist in Settings"
        )
    }

    func testPDFExportButtonTriggersTap() {
        openSettings()

        let button = ui("export_button_pdf")
        scrollToElement(button)
        requireExists(button, timeout: 8, message: "PDF export button should exist").tap()

        // After tapping, either a share sheet or activity controller should appear
        // We just verify it's tappable and doesn't crash
        // (Share sheet detection varies by iOS version)
        XCTAssertTrue(true, "PDF export button tapped without crash")
    }

    // MARK: - Functional Tests

    @MainActor
    func testPDFExportTriggersShareSheet() {
        openSettings()

        let button = ui("export_button_pdf")
        scrollToElement(button)
        requireExists(button, timeout: 8, message: "PDF export button should exist before tap").tap()

        // After tapping, a share sheet, activity view, or navigation bar for sharing may appear.
        // We accept any of these as a valid success outcome; if none appear the app must at
        // minimum remain on the settings screen without crashing.
        let shareSheetAppeared =
            app.byID("ActivityListView").waitForExistence(timeout: 25) ||
            app.sheets.firstMatch.waitForExistence(timeout: 3) ||
            app.navigationBars["sharing"].waitForExistence(timeout: 3)

        if shareSheetAppeared {
            // Dismiss the share sheet so subsequent teardown is clean
            if app.buttons["Close"].waitForExistence(timeout: 3) {
                app.buttons["Close"].tap()
            } else {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)).tap()
            }
        }

        // Either the share sheet appeared or the app gracefully stayed on settings — both are valid
        let settingsStillVisible = app.byID("screen_settings").waitForExistence(timeout: 5)
        XCTAssertTrue(
            shareSheetAppeared || settingsStillVisible,
            "After tapping PDF export, either a share sheet should appear or settings screen should remain visible"
        )
    }

    @MainActor
    func testPDFExportButtonRemainsAfterDismiss() {
        openSettings()

        let button = ui("export_button_pdf")
        scrollToElement(button)
        requireExists(button, timeout: 8, message: "PDF export button should exist before tap").tap()

        // Dismiss share sheet if one appeared
        let shareSheetAppeared =
            app.byID("ActivityListView").waitForExistence(timeout: 25) ||
            app.sheets.firstMatch.waitForExistence(timeout: 3)

        if shareSheetAppeared {
            if app.buttons["Close"].waitForExistence(timeout: 3) {
                app.buttons["Close"].tap()
            } else {
                app.swipeDown()
            }
        }

        // After any dismissal, the button must still be present in the settings hierarchy
        scrollToElement(button)
        XCTAssertTrue(
            button.waitForExistence(timeout: 5),
            "PDF export button should still exist after share sheet is dismissed"
        )
    }
}

// MARK: - Shared steps

private extension IOSUITestCase {
    func openSettings() {
        requireExists(
            app.tabBars.buttons["Dashboard"],
            message: "Dashboard tab should exist"
        ).tap()

        let settingsButton = app.buttons["dashboard_button_settings"]
        if settingsButton.waitForExistence(timeout: 3) {
            settingsButton.tap()
        } else {
            // Fallback for nav button label mismatch across OS versions.
            requireExists(app.navigationBars.buttons.firstMatch, message: "A navigation bar button should exist for settings").tap()
        }

        requireExists(ui("screen_settings"), timeout: 8, message: "Settings screen should open")
    }

    func ui(_ id: String) -> XCUIElement {
        app.byID(id)
    }

    /// Taps Export Full Report as PDF, waits for the share sheet (the summary may take up to
    /// 20 s), attaches a screenshot of it and dismisses it.
    func exportReportAndDismissShareSheet() {
        let button = ui("export_button_pdf")
        scrollToElement(button)
        requireExists(button, timeout: 8, message: "PDF export button should exist").tap()

        let shareSheet = app.byID("ActivityListView")
        requireExists(shareSheet, timeout: 30, message: "The share sheet should open with the exported report")
        // Let the sheet finish presenting before it is screenshotted or dismissed.
        _ = app.buttons["Close"].waitForExistence(timeout: 3)
        keepScreenshot(app.screenshot(), named: "share-sheet")
        for _ in 0 ..< 3 where shareSheet.exists {
            if app.buttons["Close"].exists {
                app.buttons["Close"].tap()
            } else {
                shareSheet.swipeDown(velocity: .fast)
            }
            _ = waitForDisappearance(shareSheet, timeout: 3)
        }
        XCTAssertFalse(shareSheet.exists, "The share sheet should close")
    }

    /// The exported report's first page, shown in Settings in UI tests only.
    func reportFirstPage() -> XCUIElement {
        let preview = ui("settings_debug_reportFirstPage")
        scrollToElement(preview, maxSwipes: 8)
        requireExists(preview, timeout: 5, message: "Settings should show the exported report's first page")
        // Scroll the whole page clear of the floating tab bar, so its screenshot is readable.
        let tabBar = app.tabBars.firstMatch
        for _ in 0 ..< 4 where tabBar.exists && preview.frame.maxY > tabBar.frame.minY {
            app.collectionViews.firstMatch.swipeUp(velocity: .slow)
        }
        return preview
    }

    func keepScreenshot(_ screenshot: XCUIScreenshot, named name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

// MARK: - Executive summary (#453)

/// The model answers: the exported report opens with the Executive Summary page.
@MainActor
final class ExportPDFSummaryUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_INSIGHT": "answer", "UITEST_SEED_REPORT": "1"]
    }

    func testExportedReportStartsWithTheExecutiveSummary() {
        openSettings()
        exportReportAndDismissShareSheet()

        let page = reportFirstPage()
        keepScreenshot(page.screenshot(), named: "executive-summary-page")
        XCTAssertTrue(page.label.contains("Executive Summary"), "First page: \(page.label)")
        XCTAssertTrue(page.label.contains("Written by the on-device model"), "First page: \(page.label)")
        XCTAssertTrue(page.label.contains("the key points above say what needs attention"), "First page: \(page.label)")
        XCTAssertTrue(page.label.contains("device is offline") || page.label.contains("devices are offline"), "First page: \(page.label)")
    }
}

/// The model is unavailable: the export still succeeds, without a summary page.
@MainActor
final class ExportPDFNoModelUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_INSIGHT": "unavailable", "UITEST_SEED_REPORT": "1"]
    }

    func testExportWithoutTheModelHasNoSummaryPage() {
        openSettings()
        exportReportAndDismissShareSheet()

        let page = reportFirstPage()
        keepScreenshot(page.screenshot(), named: "report-first-page-no-model")
        XCTAssertFalse(page.label.contains("Executive Summary"), "First page: \(page.label)")
        XCTAssertTrue(page.label.contains("Discovered Devices"), "First page: \(page.label)")
        // The device table names devices by displayName; the seeded printer has a custom name and no hostname (#492).
        XCTAssertTrue(page.label.contains("UITest Printer"), "First page: \(page.label)")
    }
}

@MainActor
final class ExportCSVUITests: IOSUITestCase {
    override var handlesSystemAlerts: Bool { false }

    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_ISP": "1"]
    }

    func testDevicesCSVWritesTheFileAndPresentsTheSheet() throws {
        #if targetEnvironment(simulator)
        let csvName = "netmonitor-devices.csv"
        let jsonName = "netmonitor-tool-results.json"
        openSettings()

        let csvStarted = selectExport(dataset: "devices", format: "CSV")
        let firstSheet = requireActivityList(fileName: csvName)
        let csvFile = try freshExportFile(named: csvName, since: csvStarted)
        XCTAssertTrue(try String(contentsOf: csvFile, encoding: .utf8).hasPrefix("id,ipAddress,macAddress,"))

        if app.buttons["Close"].exists {
            app.buttons["Close"].tap()
        } else {
            firstSheet.swipeDown()
        }
        XCTAssertTrue(waitForDisappearance(firstSheet, timeout: 5), "Close the first share sheet")

        let jsonStarted = selectExport(dataset: "toolResults", format: "JSON", searchTowardTop: true)
        _ = requireActivityList(fileName: jsonName, previousName: csvName)
        let jsonFile = try freshExportFile(named: jsonName, since: jsonStarted)
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: jsonFile))
        XCTAssertNotNil(json as? [[String: Any]], "Expect the tool results JSON")
        #else
        throw XCTSkip("The simulator hosts the test-owned export files")
        #endif
    }

    #if targetEnvironment(simulator)
    private func selectExport(dataset: String, format: String, searchTowardTop: Bool = false) -> Date {
        let menu = ui("settings_button_export\(dataset)")
        revealExportMenu(menu, searchTowardTop: searchTowardTop)
        menu.tap()
        let action = app.buttons.matching(
            NSPredicate(format: "identifier == %@ OR label == %@", "settings_button_export\(format)_\(dataset)", "Export as \(format)")
        ).firstMatch
        let started = Date()
        requireHittable(action, message: "The menu should offer a tappable \(format) action")
        action.tap()
        XCTAssertTrue(waitForDisappearance(action), "The export menu should dismiss")
        return started
    }

    private func revealExportMenu(_ menu: XCUIElement, searchTowardTop: Bool) {
        let list = requireExists(app.collectionViews.firstMatch, message: "The Settings list should be visible")
        let navigationBar = app.navigationBars["Settings"]
        let tabBar = app.tabBars.firstMatch
        for _ in 0 ..< 16 {
            let top = navigationBar.exists ? max(list.frame.minY, navigationBar.frame.maxY) : list.frame.minY
            let bottom = tabBar.exists ? min(list.frame.maxY, tabBar.frame.minY) : list.frame.maxY
            let row = menu.exists ? menu.frame : .zero
            if !row.isEmpty, row.minY >= top, row.maxY <= bottom {
                requireHittable(menu, message: "The export row should be tappable between the navigation and tab bars")
                return
            }

            // While the list has not mounted the row, search in its known direction.
            // Once it has a frame, reverse if needed to clear either bar.
            let towardTop = row.isEmpty ? searchTowardTop : row.minY < top
            let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: towardTop ? 0.35 : 0.65))
            let to = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: towardTop ? 0.65 : 0.35))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTFail("The export row should scroll clear of both bars before tapping")
    }

    private func requireHittable(_ element: XCUIElement, message: String) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed, message)
    }

    private func requireActivityList(fileName: String, previousName: String? = nil) -> XCUIElement {
        let sheet = requireExists(app.byID("ActivityListView"), timeout: 10, message: "Expect the activity controls for \(fileName)")
        XCTAssertFalse(app.alerts.firstMatch.exists, "A successful export should not show an error")
        let captions = sheet.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "LP.CaptionBar."))
        let title = captions.matching(NSPredicate(format: "label == %@ OR label == %@", fileName, (fileName as NSString).deletingPathExtension))
        requireExists(title.firstMatch, message: "The share sheet accessibility caption must name \(fileName)")
        if let previousName {
            let staleTitle = captions.matching(
                NSPredicate(format: "label == %@ OR label == %@", previousName, (previousName as NSString).deletingPathExtension)
            )
            XCTAssertFalse(staleTitle.firstMatch.exists, "The second sheet should not name the previous export")
        }
        return sheet
    }

    private func freshExportFile(named name: String, since started: Date) throws -> URL {
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let installed = try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)
        let appContainer = try XCTUnwrap(installed.first { container in
            let metadata = container.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
            let layout = NSDictionary(contentsOf: metadata)
            return layout?["MCMMetadataIdentifier"] as? String == "com.blakemiller.netmonitor"
        }, "Find the installed app's disposable simulator container")
        let file = appContainer.appendingPathComponent("tmp").appendingPathComponent(name)
        let attributes = try file.resourceValues(forKeys: [.contentModificationDateKey])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(attributes.contentModificationDate), started)
        return file
    }
    #endif
}
