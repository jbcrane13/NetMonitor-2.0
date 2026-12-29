import XCTest

@MainActor
final class MacPairingUITests: IOSUITestCase {

    // MARK: - Settings Connection Section

    func testSettingsScreenExists() throws {
        openSettings()
        XCTAssertTrue(app.byID("screen_settings").waitForExistence(timeout: 5))
    }

    // MARK: - Mac Pairing Sheet

    func testOpenPairingSheet() throws {
        openSettings()
        openPairingSheet()
    }

    func testPairingScreenElements() throws {
        openSettings()
        openPairingSheet()
        XCTAssertTrue(app.buttons["pairing_button_cancel"].exists)
        XCTAssertTrue(app.navigationBars["Connect to Mac"].exists)
    }

    /// Without `--fake-mac-pairing` the app finds no Mac, and says so at once: it doesn't search (#1056).
    func testNoMacsFoundWithoutTheFakeMac() throws {
        openSettings()
        openPairingSheet()
        requireExists(app.byID("pairing_label_empty"), message: "The sheet should show its empty state")
        XCTAssertTrue(app.staticTexts["No Macs Found"].exists, "The empty state should say no Mac was found")
        XCTAssertFalse(app.byID("pairing_label_searching").exists, "The app shouldn't be searching")
        // A search that started and failed shows "No Macs Found" too, but puts its error here.
        XCTAssertTrue(app.staticTexts["Browsing…"].exists, "The status shouldn't be a failed search's error")
    }

    func testManualConnectionToggle() throws {
        openSettings()
        openPairingSheet()
        requireExists(app.buttons["pairing_toggle_manual"], message: "The sheet should offer a manual connection").tap()
        requireExists(app.textFields["macPairing_textfield_host"], message: "The host field should show")
        XCTAssertTrue(app.textFields["macPairing_textfield_port"].exists)
        XCTAssertTrue(app.byID("pairing_button_manualConnect").exists)
    }

    func testManualHostInput() throws {
        openSettings()
        openPairingSheet()
        requireExists(app.buttons["pairing_toggle_manual"], message: "The sheet should offer a manual connection").tap()
        let hostField = requireExists(app.textFields["macPairing_textfield_host"], message: "The host field should show")
        hostField.tap()
        hostField.typeText("192.0.2.100")
        XCTAssertEqual(hostField.value as? String, "192.0.2.100")
    }

    func testCancelDismissesPairingSheet() throws {
        openSettings()
        openPairingSheet()
        app.buttons["pairing_button_cancel"].tap()
        XCTAssertTrue(waitForDisappearance(app.byID("screen_macPairing"), timeout: 5), "Cancel should close the sheet")
    }

    // MARK: - Functional Tests

    func testMacPairingScreenElementsVisible() throws {
        openSettings()
        openPairingSheet()
        requireExists(app.byID("pairing_label_empty"), message: "The sheet should show its empty state")
        XCTAssertTrue(app.buttons["pairing_toggle_manual"].exists, "The sheet should offer a manual connection")
    }

    func testMacPairingCancelReturnToSettings() throws {
        openSettings()
        openPairingSheet()
        app.buttons["pairing_button_cancel"].tap()
        XCTAssertTrue(
            app.byID("screen_settings").waitForExistence(timeout: 5),
            "Settings screen should reappear after cancelling Mac pairing"
        )
    }

    // MARK: - Helpers

    private func openSettings() {
        requireExists(app.tabBars.buttons["Dashboard"], message: "Dashboard tab should exist").tap()

        let settingsButton = app.buttons["dashboard_button_settings"]
        if settingsButton.waitForExistence(timeout: 3) {
            settingsButton.tap()
        } else {
            requireExists(app.navigationBars.buttons.firstMatch, message: "A navigation bar button should exist for settings").tap()
        }

        requireExists(app.byID("screen_settings"), timeout: 8, message: "Settings screen should open")
    }

    private func openPairingSheet() {
        requireExists(app.buttons["settings_button_connectMac"], message: "Settings should offer Connect to Mac").tap()
        requireExists(app.byID("screen_macPairing"), timeout: 8, message: "The pairing sheet should open")
    }
}
