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
        let host = NSHostingView(rootView: view)
        host.sceneBridgingOptions = [.toolbars]
        window.contentView = host
        window.orderBack(nil)
    }

    func close() {
        observer.map(NotificationCenter.default.removeObserver)
        if let sheet = window.attachedSheet {
            window.endSheet(sheet)
        }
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
