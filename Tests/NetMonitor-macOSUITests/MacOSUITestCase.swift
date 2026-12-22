import CoreGraphics
import XCTest

/// Shared base class for deterministic macOS UI tests.
///
/// Mirrors the iOS ``IOSUITestCase`` pattern: launches with `--uitesting`
/// flags so the app enters a lightweight test mode (monitoring disabled,
/// auto-start off), and provides common helpers used across outcome and
/// interaction-flow tests.
///
/// macOS 27 treats a synthesized `tap()` as a no-op, so every helper and test
/// in this target uses `click()` (#352).
@MainActor
class MacOSUITestCase: XCTestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["--uitesting"]
        app.launchEnvironment["UITEST_MODE"] = "1"
        app.launchEnvironment["XCUITest"] = "1"
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10),
                      "App main window should appear after launch")
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    // MARK: - Helpers

    /// Assert an element exists within a timeout and return it.
    @discardableResult
    func requireExists(
        _ element: XCUIElement,
        timeout: TimeInterval = 5,
        message: String
    ) -> XCUIElement {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), message)
        return element
    }

    /// Wait for an element to disappear.
    @discardableResult
    func waitForDisappearance(_ element: XCUIElement, timeout: TimeInterval = 3) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)
        return result == .completed
    }

    /// Clear an existing text field and type new text.
    func clearAndTypeText(_ text: String, into element: XCUIElement) {
        requireExists(element, timeout: 5, message: "Expected text input before typing")
        element.click()

        if let currentValue = element.value as? String,
           !currentValue.isEmpty,
           currentValue != element.placeholderValue {
            element.click()
            element.typeKey("a", modifierFlags: .command)
            element.typeText(text)
        } else {
            element.typeText(text)
        }
    }

    /// Empty a text field (tool fields are prefilled with the last-used target).
    func clearText(in element: XCUIElement) {
        requireExists(element, timeout: 5, message: "Expected text input before clearing")
        element.click()
        element.typeKey("a", modifierFlags: .command)
        element.typeKey(.delete, modifierFlags: [])
    }

    /// An element's value as text. Switches report a number, so `value as? String` is nil.
    func stringValue(_ element: XCUIElement) -> String {
        "\(element.value ?? "")"
    }

    /// Captures a screenshot of the app's window and attaches it to the test for visual review.
    func captureScreenshot(named name: String) {
        guard let attachment = windowAttachment(named: name) else { return }
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A picture of the app's window, never of the screen: on macOS `app.screenshot()` covers the
    /// whole display, with whatever else is open on the host. A window capture still shows what
    /// lies on top of it, so this looks right before and right after, and drops the picture if
    /// either look finds something there. A skipped picture is logged and doesn't fail the test.
    func windowAttachment(named name: String) -> XCTAttachment? {
        let window = app.windows.firstMatch
        guard window.exists else {
            print("Screenshot '\(name)' skipped: no app window")
            return nil
        }
        let frame = window.frame
        guard isUncovered(frame, name: name) else { return nil }
        let screenshot = window.screenshot()
        guard isUncovered(frame, name: name) else { return nil }
        print("Screenshot '\(name)' captured: window frame \(frame), image size \(screenshot.image.size)")
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        return attachment
    }

    private func isUncovered(_ frame: CGRect, name: String) -> Bool {
        let above = windowsOnTop(of: frame)
        if above?.isEmpty == true { return true }
        print("Screenshot '\(name)' skipped: \(above?.joined(separator: ", ") ?? "app window not listed")")
        return false
    }

    /// Owner and bounds of each window of another process above the app's window at `frame`, or nil
    /// when that window can't be told apart. Needs no permission: no titles, no contents.
    private func windowsOnTop(of frame: CGRect) -> [String]? {
        // Front to back.
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        let processes = Set(windows.filter { ($0[kCGWindowOwnerName as String] as? String)?.hasPrefix("NetMonitor") == true }
            .compactMap { $0[kCGWindowOwnerPID as String] as? Int })
        // With a second NetMonitor running, its window could be taken for the one under test.
        guard processes.count == 1, let appProcess = processes.first else { return nil }
        var above: [String] = []
        for info in windows {
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            guard let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary) else { continue }
            if info[kCGWindowOwnerPID as String] as? Int == appProcess {
                // Its own sheets and popovers above the window are part of the picture.
                if abs(bounds.minX - frame.minX) < 2, abs(bounds.minY - frame.minY) < 2,
                   abs(bounds.width - frame.width) < 2, abs(bounds.height - frame.height) < 2 {
                    return above
                }
            } else if bounds.intersects(frame), !isDockShell(info, owner: owner, bounds: bounds) {
                above.append("\(owner) \(bounds)")
            }
        }
        return nil
    }

    /// The Dock keeps a transparent window at its own level over the whole display.
    private func isDockShell(_ info: [String: Any], owner: String, bounds: CGRect) -> Bool {
        owner == "Dock" && info[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.dockWindow))
            && bounds == CGDisplayBounds(CGMainDisplayID())
    }

    /// Poll until at least one of the given elements exists.
    func waitForEither(_ elements: [XCUIElement], timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if elements.contains(where: { $0.exists }) {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return false
    }

    /// Shorthand for finding any descendant by accessibility identifier.
    func ui(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    // MARK: - Navigation

    /// Click a sidebar item and wait for its detail pane.
    func navigateToSidebar(_ section: String) {
        // The row's id is stamped onto its icon and label on macOS 27, so match the first.
        let sidebarItem = ui("sidebar_nav_\(section)").firstMatch
        requireExists(sidebarItem, timeout: 5,
                      message: "Sidebar item sidebar_nav_\(section) should exist")
        sidebarItem.click()
        requireExists(ui("contentView_nav_\(section)").firstMatch, timeout: 5,
                      message: "Detail pane contentView_nav_\(section) should appear after selecting sidebar_\(section)")
    }

    /// Navigate to the Tools detail pane, click a tool card, and verify the tool
    /// sheet opens by checking for a known element inside the sheet.
    func openTool(cardID: String, sheetElement: String) {
        navigateToSidebar("tools")
        let card = ui(cardID).firstMatch
        requireExists(card, timeout: 5, message: "Tool card \(cardID) should exist")
        card.click()
        requireExists(ui(sheetElement), timeout: 5,
                      message: "Sheet element \(sheetElement) should appear after opening \(cardID)")
    }

    /// Close the currently open tool sheet via its close button and verify the
    /// tool card grid reappears.
    func closeTool(closeButtonID: String, cardID: String) {
        let closeButton = app.buttons[closeButtonID]
        requireExists(closeButton, message: "Close button \(closeButtonID) should exist")
        closeButton.click()
        XCTAssertTrue(waitForDisappearance(closeButton), "Sheet should close")
        requireExists(ui(cardID).firstMatch, timeout: 5,
                      message: "Tool card \(cardID) should reappear after closing sheet")
    }
}
