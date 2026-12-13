import XCTest

/// #725 user flow: a grouping or interface change that can't be saved tells the user.
/// `UITEST_SEED_DEVICE_GROUP=1` saves "UITest Studio Mac" with two interfaces (192.168.1.60 and
/// 192.168.1.13); with `UITEST_GROUP_WRITE_FAILS=1` every grouping write from device detail fails.
@MainActor
final class DeviceDetailActionErrorUITests: PresenceUITestCase {
    override var additionalLaunchEnvironment: [String: String] {
        ["UITEST_FAKE_DEVICES": "1", "UITEST_SCAN_CLOCK": "1", "UITEST_SEED_DEVICE_GROUP": "1", "UITEST_GROUP_WRITE_FAILS": "1"]
    }

    /// The alert with `message`, once it is on screen.
    private func alert(saying message: String) -> XCUIElement {
        let alert = app.alerts.firstMatch
        requireExists(alert, timeout: 8, message: "A failed change should show an alert: \(message)")
        XCTAssertTrue(alert.staticTexts[message].exists, "The alert should say what failed: \(alert.debugDescription)")
        return alert
    }

    private func keepEvidence(named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAFailedInterfaceChangeIsShownAndGoesOnceDismissed() {
        scan()
        openDeviceList()
        requireExists(row("192.168.1.13"), timeout: 10, message: "The list should show the device").tap()
        let interfaces = ui("deviceDetail_section_interfaces")
        scrollToElement(interfaces)
        requireExists(interfaces, timeout: 8, message: "Detail should list the device's interfaces")

        // Remove this interface, confirmed: the write fails, and the app says so.
        let remove = ui("deviceDetail_button_removeInterface_192_168_1_60")
        scrollToElement(remove)
        requireExists(remove, timeout: 5, message: "Each interface offers Remove this interface").tap()
        requireExists(app.buttons["Remove Interface"].firstMatch, timeout: 5, message: "Removing an interface with notes asks first").tap()
        let removal = alert(saying: "The interface couldn't be removed. Try again.")
        keepEvidence(named: "725-ios-1-removal-failed")
        removal.buttons["OK"].firstMatch.tap()
        XCTAssertTrue(waitForDisappearance(removal, timeout: 5), "OK dismisses the alert")
        XCTAssertTrue(ui("deviceDetail_row_interface_192_168_1_60").exists, "The interface is still there")

        // Not the same device: a second failure shows its own message, not the first one again.
        let separate = ui("deviceDetail_button_notSameDevice_192_168_1_60")
        scrollToElement(separate)
        requireExists(separate, timeout: 5, message: "Each interface offers Not the same device").tap()
        let separation = alert(saying: "The interface couldn't be separated. Try again.")
        keepEvidence(named: "725-ios-2-separation-failed")
        separation.buttons["OK"].firstMatch.tap()
        XCTAssertTrue(waitForDisappearance(separation, timeout: 5), "OK dismisses the alert")
        XCTAssertFalse(ui("deviceDetail_toast_undo").exists, "Nothing was separated, so there is nothing to undo")
        XCTAssertTrue(ui("deviceDetail_row_interface_192_168_1_60").exists, "The interface is still there")
    }
}
