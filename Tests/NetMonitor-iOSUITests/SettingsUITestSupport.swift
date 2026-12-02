import XCTest

/// Helpers for the Settings screen's UI tests. The screen is one long lazy list: a row below the fold is
/// not in the accessibility tree until it is scrolled into view, so a lookup without a scroll misses it.
extension XCUIApplication {
    /// Scrolls the Settings list until `target` is on screen, then returns it. Fails the test if it never
    /// gets there, so a missing or unreachable control is a failure and not a silent pass.
    @discardableResult
    func scrollSettings(
        to target: XCUIElement,
        maxSwipes: Int = 14,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let list = byID("screen_settings")
        for _ in 0..<maxSwipes where !(target.exists && target.isHittable) {
            list.swipeUp(velocity: .slow)
        }
        for _ in 0..<maxSwipes where !(target.exists && target.isHittable) {
            list.swipeDown(velocity: .slow)
        }
        XCTAssertTrue(
            target.waitForExistence(timeout: 3) && target.isHittable,
            "\(target) should be on screen and hittable after scrolling Settings",
            file: file,
            line: line
        )
        return target
    }

    /// A Settings stepper: its value, and the increment and decrement buttons iOS 26+ names `<id>-Increment`
    /// and `<id>-Decrement`.
    func settingsStepper(_ identifier: String) -> SettingsStepper {
        SettingsStepper(
            control: steppers[identifier],
            increment: buttons["\(identifier)-Increment"],
            decrement: buttons["\(identifier)-Decrement"]
        )
    }
}

struct SettingsStepper {
    let control: XCUIElement
    let increment: XCUIElement
    let decrement: XCUIElement

    /// What the stepper shows now, such as "4" or "1.5s".
    var shownValue: String { control.value as? String ?? "" }
}
