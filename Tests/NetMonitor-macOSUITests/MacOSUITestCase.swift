import AppKit
import CoreGraphics
import ImageIO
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

    /// Extra launch arguments, after `--uitesting`.
    var additionalLaunchArguments: [String] { [] }

    override func setUpWithError() throws {
        continueAfterFailure = false
        // Xcode's click code looks up the display before the runner has set up CoreGraphics, and then aborts (#1047).
        _ = CGMainDisplayID()
        launchApp(additionalLaunchArguments)
    }

    /// Starts a new `app` with the dashboard's public-IP and ping fixtures (#1153).
    /// Relaunching the same `app` keeps its environment.
    func launchApp(_ arguments: [String] = []) {
        app = XCUIApplication()
        app.launchArguments += ["--uitesting"] + arguments
        app.launchEnvironment.merge(["UITEST_MODE", "XCUITest", "UITEST_FAKE_ISP", "UITEST_FAKE_PING"].map { ($0, "1") }) { $1 }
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

    /// Captures a screenshot of the app's window, or of another of its windows such as an open menu,
    /// and attaches it to the test for visual review. `elements` crops it to the area they cover, which keeps the
    /// sidebar's network names out; when that fails there is no picture.
    func captureScreenshot(named name: String, of target: XCUIElement? = nil, croppedTo elements: [XCUIElement]? = nil) {
        guard let attachment = windowAttachment(named: name, of: target, croppedTo: elements) else { return }
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A picture of the app's window, never of the screen: on macOS `app.screenshot()` covers the
    /// whole display, and an element's screenshot is cut out of the composited screen, so it takes
    /// whatever passes over it. `screencapture -l` records the window's own pixels (and its sheets).
    /// It is also skipped with anything from another process on top, looked at right before and
    /// right after. A skipped picture is logged and doesn't fail the test.
    /// `target` is another window of the app, such as an open menu; the main window by default.
    func windowAttachment(named name: String, of target: XCUIElement? = nil, croppedTo elements: [XCUIElement]? = nil) -> XCTAttachment? {
        // Never asks: without the permission there is no picture, and no prompt.
        guard CGPreflightScreenCaptureAccess() else { return logSkipped(name, "no screen-capture permission") }
        let window = target ?? app.windows.firstMatch
        guard window.exists else { return logSkipped(name, "no app window") }
        let frame = window.frame
        let area = elements?.filter(\.exists).map(\.frame).filter { !$0.isEmpty }.reduce(CGRect.null) { $0.union($1) }.intersection(frame)
        guard area?.isEmpty != true else { return logSkipped(name, "nothing to crop to") }
        guard let windowID = uncoveredWindow(at: frame, name: name) else { return nil }

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l\(windowID)", file.path]
        let finished = DispatchSemaphore(value: 0)
        capture.terminationHandler = { _ in finished.signal() }
        do {
            try capture.run()
        } catch {
            return logSkipped(name, "screencapture did not start: \(error.localizedDescription)")
        }
        guard finished.wait(timeout: .now() + 10) == .success else {
            capture.terminate()
            if finished.wait(timeout: .now() + 2) != .success { kill(capture.processIdentifier, SIGKILL) }
            return logSkipped(name, "screencapture did not finish")
        }
        guard capture.terminationStatus == 0, var data = try? Data(contentsOf: file),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              var image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return logSkipped(name, "screencapture wrote no picture (status \(capture.terminationStatus))")
        }
        guard let after = uncoveredWindow(at: frame, name: name) else { return nil }
        guard after == windowID else { return logSkipped(name, "another window took its place") }
        if let area {
            let scale = CGFloat(image.width) / frame.width
            let pixels = CGRect(x: (area.minX - frame.minX) * scale, y: (area.minY - frame.minY) * scale,
                                width: area.width * scale, height: area.height * scale)
            guard let cropped = image.cropping(to: pixels),
                  let png = NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:]) else {
                return logSkipped(name, "it could not be cropped")
            }
            (image, data) = (cropped, png)
        }

        print("Screenshot '\(name)' captured: window frame \(frame), image \(image.width)x\(image.height) px")
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        return attachment
    }

    private func logSkipped(_ name: String, _ reason: String) -> XCTAttachment? {
        print("Screenshot '\(name)' skipped: \(reason)")
        return nil
    }

    /// The window number of the app's window at `frame` when nothing lies on it.
    private func uncoveredWindow(at frame: CGRect, name: String) -> Int? {
        guard let found = appWindow(at: frame) else {
            _ = logSkipped(name, "app window not listed")
            return nil
        }
        guard found.above.isEmpty else {
            _ = logSkipped(name, found.above.joined(separator: ", "))
            return nil
        }
        return found.number
    }

    /// The app, and the name isolated test-host builds give it. Matching by name would also take in
    /// the UI test runner.
    private static let appBundleIDs = ["com.netmonitor.NetMonitor", "com.netmonitor.NetMonitor.xcuitest"]

    /// The app's window at `frame`, with the owner and bounds of each window of another process
    /// above it; nil when it can't be told apart. The list needs no permission: no titles, no contents.
    private func appWindow(at frame: CGRect) -> (number: Int, above: [String])? {
        // Front to back.
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        let processes = Set(Self.appBundleIDs.flatMap(NSRunningApplication.runningApplications(withBundleIdentifier:))
            .map { Int($0.processIdentifier) })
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
                    return (info[kCGWindowNumber as String] as? Int).map { ($0, above) }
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
