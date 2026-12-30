import AppKit
import Testing
@testable import NetMonitor_macOS

/// "Open NetMonitor" and a click on an alert, with the app's own main window put away (#958).
@Suite("Opening the main window (#958)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct OpenMainWindowTests {
    enum Way: CaseIterable { case menuBar, alert }

    @Test(arguments: Way.allCases) func aMinimizedWindowComesBackFromTheDock(way: Way) async throws {
        let window = try await mainWindow()
        window.miniaturize(nil)
        try await HostedWindow.waitUntil("the window is in the Dock") { window.isMiniaturized && !window.isVisible }

        try await open(way)

        #expect(openWindows == [window], "The same window, and no second one")
        #expect(!window.isMiniaturized)
    }

    @Test(arguments: Way.allCases) func aClosedWindowIsReplacedByANewOne(way: Way) async throws {
        try await mainWindow().close()
        try await HostedWindow.waitUntil("no main window is left") { openWindows.isEmpty }

        try await open(way)

        #expect(openWindows.count == 1)
    }

    /// The main scene's windows on screen or in the Dock. A window another suite hosts can't be minimized.
    private var openWindows: [NSWindow] {
        NSApp.windows.filter { $0.styleMask.contains(.miniaturizable) && ($0.isVisible || $0.isMiniaturized) }
    }

    /// The app's one main window on screen, whatever a failed case left behind.
    private func mainWindow() async throws -> NSWindow {
        openWindows.filter(\.isMiniaturized).forEach { $0.deminiaturize(nil) }
        if openWindows.isEmpty { WindowOpener.shared.openMainWindow() }
        try await HostedWindow.waitUntil("the app's window is on screen") { openWindows.contains(where: \.isVisible) }
        let window = openWindows.first { $0.isVisible }
        openWindows.filter { $0 !== window }.forEach { $0.close() }
        return try #require(window)
    }

    /// Ends when a main window is on screen and has had time to be joined by a second one.
    private func open(_ way: Way) async throws {
        switch way {
        case .menuBar:
            WindowOpener.shared.openMainWindow()
        case .alert:
            NotificationRouter.shared.open(.devices)
            NotificationRouter.shared.pending = nil
        }
        try await HostedWindow.waitUntil("a main window is on screen") { openWindows.contains(where: \.isVisible) }
        try await Task.sleep(for: .milliseconds(500))
        openWindows.forEach { $0.orderBack(nil) }
    }
}
