import XCTest

// Full survey→capture→export E2E blocked by missing floor-plan test-seam. See audit 2026-04-21.
// Currently achievable: entry, shortcut-setup dismissal, export button presence.
// Future: add testSeam to load a floor plan before takeMeasurement.

@MainActor
final class WiFiHeatmapSurveyExportE2ETests: IOSUITestCase {
    /// Saves a finished survey, so the export test has a floor plan to share.
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_SEED_HEATMAP": "1"] }

    private func navigateToHeatmap() {
        openTool(card: "tools_card_wi-fi_heatmap", screen: "screen_heatmapSurvey")
    }

    private func ui(_ id: String) -> XCUIElement {
        app.byID(id)
    }

    // MARK: - Tests

    func testHeatmapEntryAndShortcutSetupDismissal() {
        navigateToHeatmap()

        // If the shortcut-setup sheet appears, dismiss it
        let shortcutSkip = ui("shortcutSetup_button_skip")
        if shortcutSkip.waitForExistence(timeout: 3) {
            shortcutSkip.tap()
            // Wait for sheet to disappear
            waitForDisappearance(shortcutSkip, timeout: 2)
        }

        // Assert heatmap canvas container exists or empty-state prompt exists
        let canvasContainer = ui("heatmap_canvas_container")
        // With no floor plan the start screen offers Import Floor Plan (`chooseFile` is in its dialog).
        let importPrompt = app.buttons["heatmap_button_import"]

        XCTAssertTrue(
            waitForEither([canvasContainer, importPrompt], timeout: 5),
            "Either canvas container or import prompt should be visible after dismissing shortcut setup"
        )

        captureScreenshot(named: "Heatmap_EntryAfterShortcutDismissal")
    }

    func testHeatmapExportButtonPresentsShareSheet() {
        // The share button is in the toolbar once a floor plan is loaded.
        openSeededHeatmapSurvey()

        // Assert share button exists
        let shareButton = ui("heatmap_button_share")
        requireExists(shareButton, timeout: 5, message: "Share button should be visible")

        // The seeded survey has measurements, so Share is enabled and must present the share sheet
        // (a UIActivityViewController: its SwiftUI id may not reach XCUI, so its system view counts too).
        XCTAssertTrue(shareButton.isEnabled, "Share should be enabled for the seeded survey's measurements")
        shareButton.tap()
        let shareSheet = ui("heatmap_sheet_share")
        let activityView = app.otherElements["ActivityListView"]
        XCTAssertTrue(waitForEither([shareSheet, activityView], timeout: 5), "Share sheet should appear when Share is tapped")
        captureScreenshot(named: "Heatmap_ShareSheetPresented")
    }
}
