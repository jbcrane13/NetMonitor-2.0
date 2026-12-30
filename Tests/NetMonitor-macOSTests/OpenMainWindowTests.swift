import AppKit
import Testing
@testable import NetMonitor_macOS

/// "Open NetMonitor" and a click on an alert, with the app's own main window put away (#958).
@Suite("Opening the main window (#958, #1127)", .serialized, .timeLimit(.minutes(2)))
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

    enum Main: CaseIterable { case closed, minimized }

    @Test(arguments: Main.allCases, Way.allCases) func withSettingsOpenTheMainWindowShows(main: Main, way: Way) async throws {
        let window = try await mainWindow()
        let settings = try await openSettings()
        defer { closeSettings() }
        if main == .closed {
            window.close()
            try await HostedWindow.waitUntil("no main window is left") { openWindows.isEmpty }
        } else {
            window.miniaturize(nil)
            try await HostedWindow.waitUntil("the window is in the Dock") { window.isMiniaturized && !window.isVisible }
        }

        try await open(way)

        #expect(openWindows.count == 1)
        #expect(openWindows.first?.isVisible == true)
        if main == .minimized {
            #expect(openWindows == [window], "The same window back")
        }
        #expect(settings.isVisible, "Settings stays open")
    }

    /// A main window opened after Settings was first used comes after it in the app's list, so a lookup that takes
    /// Settings for a main window finds Settings first.
    @Test(arguments: Way.allCases) func theMainWindowComesInFrontOfSettings(way: Way) async throws {
        _ = try await mainWindow()
        _ = try await openSettings()
        closeSettings()
        try await mainWindow().close()
        try await HostedWindow.waitUntil("no main window is left") { openWindows.isEmpty }
        let window = try await mainWindow()
        let settings = try await openSettings()
        defer { closeSettings() }
        settings.order(.above, relativeTo: window.windowNumber)
        try await HostedWindow.waitUntil("Settings is in front of the main window") { isInFront(settings, of: window) }

        try await open(way) {
            #expect(openWindows == [window], "No second main window")
            #expect(isInFront(window, of: settings), "The main window, not Settings, is in front")
        }
    }

    /// The main scene's windows on screen or in the Dock. A window another suite hosts can't be minimized.
    private var openWindows: [NSWindow] {
        NSApp.windows.filter { $0.styleMask.contains(.miniaturizable) && ($0.isVisible || $0.isMiniaturized) }
    }

    /// SwiftUI's name for the Settings window. Tests only: by style it looks like another suite's hosted window.
    private var settingsWindows: [NSWindow] {
        NSApp.windows.filter { $0.identifier?.rawValue == "com_apple_SwiftUI_Settings_window" && $0.isVisible }
    }

    private func closeSettings() {
        settingsWindows.forEach { $0.close() }
    }

    /// Opens Settings as ⌘, does, through the app's own menu item.
    private func openSettings() async throws -> NSWindow {
        let menus = NSApp.mainMenu?.items.compactMap(\.submenu) ?? []
        menus.forEach { $0.update() }
        let found = menus.lazy.compactMap { menu in
            menu.items.firstIndex { $0.keyEquivalent == "," && $0.keyEquivalentModifierMask == .command }.map { (menu, $0) }
        }.first
        let (menu, index) = try #require(found, "the app has a Settings menu item")
        menu.performActionForItem(at: index)
        try await HostedWindow.waitUntil("Settings is on screen") { !settingsWindows.isEmpty }
        let settings = try #require(settingsWindows.first)
        settings.orderBack(nil)
        return settings
    }

    private func isInFront(_ window: NSWindow, of other: NSWindow) -> Bool {
        let order = NSApp.orderedWindows
        guard let first = order.firstIndex(of: window), let second = order.firstIndex(of: other) else { return false }
        return first < second
    }

    /// The app's one main window on screen, whatever a failed case left behind.
    private func mainWindow() async throws -> NSWindow {
        closeSettings()
        openWindows.filter(\.isMiniaturized).forEach { $0.deminiaturize(nil) }
        if openWindows.isEmpty { WindowOpener.shared.openMainWindow() }
        try await HostedWindow.waitUntil("the app's window is on screen") { openWindows.contains(where: \.isVisible) }
        let window = openWindows.first { $0.isVisible }
        openWindows.filter { $0 !== window }.forEach { $0.close() }
        return try #require(window)
    }

    /// Ends when a main window is on screen and has had time to be joined by a second one.
    private func open(_ way: Way, check: () -> Void = {}) async throws {
        switch way {
        case .menuBar:
            WindowOpener.shared.openMainWindow()
        case .alert:
            NotificationRouter.shared.open(.devices)
            NotificationRouter.shared.pending = nil
        }
        try await HostedWindow.waitUntil("a main window is on screen") { openWindows.contains(where: \.isVisible) }
        try await Task.sleep(for: .milliseconds(500))
        check()
        openWindows.forEach { $0.orderBack(nil) }
    }
}
