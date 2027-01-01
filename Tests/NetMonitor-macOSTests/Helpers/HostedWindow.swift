import AppKit
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// A real page in a window that stays behind the others, driven the way a user drives it (#680).
@MainActor
final class HostedWindow {
    let window: NSWindow
    /// How many dialogs the window has shown.
    private(set) var sheetsShown = 0
    private var observer: (any NSObjectProtocol)?
    private var clearRootView: (() -> Void)?

    init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.willBeginSheetNotification, object: window, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sheetsShown += 1 }
        }
    }

    func show(_ view: some View) {
        clearRootView = nil
        install(NSHostingView(rootView: view))
    }

    /// For pages whose teardown checks that the model container has been released.
    func showReleasingContentOnClose(_ view: some View) {
        let host = NSHostingView(rootView: Optional(view))
        clearRootView = { [weak host] in
            host?.rootView = nil
            host?.layoutSubtreeIfNeeded()
        }
        install(host)
    }

    private func install(_ host: NSHostingView<some View>) {
        host.sceneBridgingOptions = [.toolbars]
        window.contentView = host
        window.orderBack(nil)
    }

    func close() {
        observer.map(NotificationCenter.default.removeObserver)
        if let sheet = window.attachedSheet {
            window.endSheet(sheet)
        }
        clearRootView?()
        clearRootView = nil
        window.contentView = nil
        window.close()
    }

    /// The heatmap's floor plan, or nil when no survey is on screen.
    var canvas: HeatmapCanvasNS? {
        func find(_ view: NSView) -> HeatmapCanvasNS? {
            view as? HeatmapCanvasNS ?? view.subviews.lazy.compactMap(find).first
        }
        return window.contentView.flatMap(find)
    }

    /// Presses ⌘ and `key`, from the run loop as a real key press comes.
    func pressCommand(_ key: String) {
        RunLoop.main.perform { [window] in
            MainActor.assumeIsolated {
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
                )
                _ = event.map(window.performKeyEquivalent)
            }
        }
    }

    /// Presses the button titled `title` in the dialog on top of the window. False if there is none.
    func pressInDialog(_ title: String) -> Bool {
        func find(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == title {
                return button
            }
            return view.subviews.lazy.compactMap(find).first
        }
        guard let button = window.attachedSheet?.contentView.flatMap(find) else { return false }
        // From the run loop, as a real click comes. Pressed from the test's own main-actor work, the button would
        // hold up everything else on the main actor for as long as its action runs.
        RunLoop.main.perform {
            MainActor.assumeIsolated { button.performClick(nil) }
        }
        return true
    }

    /// Presses Return in the dialog on top of the window. False if nothing takes it.
    func pressReturnInDialog() -> Bool {
        guard let sheet = window.attachedSheet, let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: sheet.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        )
        else { return false }
        return sheet.performKeyEquivalent(with: event)
    }

    /// Every text in the dialog on top of the window.
    var dialogTexts: [String] {
        func texts(_ view: NSView) -> [String] {
            [(view as? NSTextField)?.stringValue].compactMap(\.self) + view.subviews.flatMap(texts)
        }
        return window.attachedSheet?.contentView.map(texts) ?? []
    }

    /// Everything in the window, toolbar included, as an assistive client finds it.
    private var accessibilityTree: [NSObject] {
        var queue: [Any] = [window]
        var visited = Set<ObjectIdentifier>()
        var found: [NSObject] = []
        while let next = queue.popLast() {
            guard let object = next as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { continue }
            found.append(object)
            queue += read("accessibilityChildren", of: object) as? [Any] ?? []
            queue += (object as? NSView)?.subviews ?? []
        }
        return found
    }

    /// The control with this accessibility identifier.
    func element(_ identifier: String) -> NSObject? {
        accessibilityTree.first { read("accessibilityIdentifier", of: $0) as? String == identifier }
    }

    /// The text of every element that has one as its value. Plain texts need `readTextAsAccessibility(true)`.
    var texts: [String] {
        accessibilityTree.compactMap { read("accessibilityValue", of: $0) as? String }
    }

    /// What the element with this accessibility identifier says.
    func text(_ identifier: String) -> String? {
        element(identifier).flatMap { (read("accessibilityValue", of: $0) ?? read("accessibilityLabel", of: $0)) as? String }
    }

    /// Where the element with this accessibility identifier is on the screen.
    func frame(_ identifier: String) -> NSRect {
        element(identifier)?.value(forKey: "accessibilityFrame") as? NSRect ?? .zero
    }

    /// Whether it is in the scroll area. Being in the window isn't enough: a hidden line can lie behind the footer (#811).
    func isInView(_ identifier: String) -> Bool {
        func find(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(find).first }
        guard element(identifier) != nil, let area = window.contentView.flatMap(find) else { return false }
        return window.convertToScreen(area.convert(area.bounds, to: nil)).contains(frame(identifier))
    }

    private func read(_ name: String, of object: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }

    /// SwiftUI builds its plain texts' accessibility elements only when an assistive client asks; this
    /// asks, in this process only. Turn it off again when the test ends.
    static func readTextAsAccessibility(_ on: Bool) {
        NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: on as NSNumber, with: "AXEnhancedUserInterface"
        )
    }

    static func waitUntil(
        _ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + stallTolerance
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition(), what, sourceLocation: sourceLocation)
    }
}
