import XCTest

@MainActor
final class GeoFenceSettingsUITests: IOSUITestCase {
    func testCanNavigateFromSettingsToGeoFenceScreen() {
        openGeoFence()

        // A fresh install has no GeoFences: the screen says so and offers the add button.
        requireExists(ui("geoFence_label_emptyState"), message: "GeoFence screen should show its empty state")
        requireExists(ui("geoFence_button_add"), message: "GeoFence screen should offer the add button")
    }

    func testGeoFenceAuthorizationActionIsVisibleWhenNotAuthorized() {
        openGeoFence()

        // The simulator has not been granted location access, so the screen asks for it.
        let grant = requireExists(
            app.buttons["geoFence_button_requestPermission"],
            message: "Grant Permission button should be visible when location access isn't granted"
        )
        XCTAssertEqual(grant.label, "Grant Permission")
    }

    func testAddGeoFenceSheetOpensAndCancels() {
        openGeoFence()

        ui("geoFence_button_add").tap()
        requireExists(ui("geoFence_textfield_name"), timeout: 8, message: "The add sheet should have a name field")
        requireExists(ui("geoFence_button_save"), message: "The add sheet should have a Save button")
        requireExists(ui("geoFence_button_cancel"), message: "The add sheet should have a Cancel button").tap()

        XCTAssertTrue(
            waitForDisappearance(ui("geoFence_textfield_name"), timeout: 5),
            "The add sheet should close after Cancel"
        )
        requireExists(ui("geoFence_label_emptyState"), message: "No GeoFence should have been added by cancelling")
    }

    private func openGeoFence() {
        openSettings()

        let geofenceLink = ui("settings_link_geoFence")
        app.scrollSettings(to: geofenceLink)
        geofenceLink.tap()
        requireExists(ui("screen_geoFence"), timeout: 8, message: "GeoFence screen should open")
    }

    private func openSettings() {
        requireExists(app.tabBars.buttons["Dashboard"], message: "Dashboard tab should exist").tap()

        let settingsButton = app.buttons["dashboard_button_settings"]
        if settingsButton.waitForExistence(timeout: 3) {
            settingsButton.tap()
        } else {
            // Fallback for nav button label mismatch across OS versions.
            requireExists(app.navigationBars.buttons.firstMatch, message: "A navigation bar button should exist for settings").tap()
        }

        requireExists(ui("screen_settings"), timeout: 8, message: "Settings screen should open")
    }

    private func ui(_ identifier: String) -> XCUIElement {
        app.byID(identifier)
    }

}
