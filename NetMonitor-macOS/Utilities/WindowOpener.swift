import SwiftUI

/// Bridges SwiftUI's `OpenWindowAction` so non-view code (menu bar popover)
/// can reopen the main window after the user has closed it.
///
/// Usage:
/// - In the WindowGroup content: `.captureOpenWindow()`
/// - From anywhere: `WindowOpener.shared.openMainWindow()`
@MainActor
final class WindowOpener {
    static let shared = WindowOpener()
    fileprivate var openWindow: OpenWindowAction?
    private init() {}

    /// Opens the main window, creating it if it was closed.
    func openMainWindow() {
        // A window in the Dock is neither visible nor able to become main; `makeKeyAndOrderFront` brings it back (#958).
        // The Settings window can become main but has no miniaturize button, so the main window is the one with it (#1127).
        let main = NSApp.windows.first { $0.isVisible && $0.canBecomeMain && $0.styleMask.contains(.miniaturizable) }
        if let window = main ?? NSApp.windows.first(where: \.isMiniaturized) {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else if let openWindow {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        } else {
            // Last resort — activate and hope SwiftUI reopens the window
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

// MARK: - View Modifier

/// Captures the `openWindow` environment action into `WindowOpener.shared`.
/// Attach to any view inside the main WindowGroup.
private struct CaptureOpenWindowModifier: ViewModifier {
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content
            .onAppear {
                WindowOpener.shared.openWindow = openWindow
            }
    }
}

extension View {
    func captureOpenWindow() -> some View {
        modifier(CaptureOpenWindowModifier())
    }
}
