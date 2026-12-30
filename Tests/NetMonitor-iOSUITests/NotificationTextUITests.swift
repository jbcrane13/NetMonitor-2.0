import XCTest

/// A scheduled scan's "device missing" alert, as the user sees it on the Home Screen (#453):
/// the model-worded body under "Written on device", or today's fixed text when the model
/// is unavailable.
@MainActor
final class NotificationTextUITests: XCTestCase {
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    /// The prompt appears once per install, or never with permission already given. Until a test has
    /// answered it, every test looks for it, but only the first in a run waits long.
    private static var hasWaitedForPrompt = false
    private static var hasAnsweredPrompt = false

    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Launches the demo, allows notifications, goes to the Home Screen and returns the
    /// alert whose text contains `expected`.
    private func deliverMissingDeviceAlert(modelAvailable: Bool, expected: String) throws -> XCUIElement {
        let app = XCUIApplication()
        app.launchArguments += ["--uitesting", "--uitesting-reset", "--uitesting-notification-demo"]
        if !modelAvailable {
            app.launchArguments.append("--uitesting-model-unavailable")
        }
        app.launchEnvironment["UITEST_FAKE_ISP"] = "1"
        app.launchEnvironment["UITEST_FAKE_PING"] = "1"
        app.launchEnvironment["UITEST_FAKE_DEVICES"] = "1"
        try app.launchWithFixtureDevices()

        // The app asks for permission once its first screen is up. A new simulator has taken over a
        // minute to show the prompt (#1067); one that already has permission never shows it.
        XCTAssertTrue(app.tabBars.buttons["Dashboard"].waitForExistence(timeout: 30), "The app's first screen should appear")
        let allow = springboard.alerts
            .matching(NSPredicate(format: "label CONTAINS %@", "Send You Notifications")).buttons["Allow"]
        if !Self.hasAnsweredPrompt, allow.waitForExistence(timeout: Self.hasWaitedForPrompt ? 5 : 120) {
            allow.tap()
            Self.hasAnsweredPrompt = true
        }
        Self.hasWaitedForPrompt = true
        sleep(1)
        XCUIDevice.shared.press(.home)

        // The banner, on screen: not an entry in the notification history.
        let alert = springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", expected)).firstMatch
        let onScreen = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: alert)
        XCTAssertEqual(
            XCTWaiter().wait(for: [onScreen], timeout: 20), .completed,
            Self.hasAnsweredPrompt
                ? "The missing-device alert should show as a banner"
                : "The permission prompt never appeared in this run, and the missing-device alert didn't show as a banner"
        )
        return alert
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testMissingDeviceAlertShowsModelTextMarkedAsWrittenOnDevice() throws {
        let banner = try deliverMissingDeviceAlert(modelAvailable: true, expected: "dropped off your network")
        attachScreenshot("notification-model-text")
        let label = banner.label
        XCTAssertTrue(label.contains("Target Down"), "Title stays the app's text: \(label)")
        XCTAssertTrue(label.contains("Written on device"), "Subtitle marks generated text: \(label)")
        XCTAssertTrue(label.contains("dropped off your network and is not answering"), "Body is the model's text: \(label)")
    }

    func testMissingDeviceAlertKeepsTodaysTextWhenTheModelIsUnavailable() throws {
        let banner = try deliverMissingDeviceAlert(modelAvailable: false, expected: "is not responding")
        attachScreenshot("notification-fixed-text")
        let label = banner.label
        XCTAssertTrue(label.contains("Target Down"), "Title: \(label)")
        XCTAssertTrue(label.contains("Garage Camera (192.168.1.41) is not responding"), "Fixed body: \(label)")
        XCTAssertFalse(label.contains("Written on device"), "No generated-text marker: \(label)")
    }
}
