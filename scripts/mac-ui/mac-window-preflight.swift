import AppKit
import CoreGraphics
import Darwin
import Foundation

// Decides whether the windows on screen allow a Mac UI test to run. Reads window owners, layers, bounds
// and titles, and never prints a title. Build: swiftc scripts/mac-ui/mac-window-preflight.swift -o <out>. Usage:
//   <out> [--prelaunch] [--xcodebuild-active]
//   --prelaunch: the app under test may have no window yet
//   --xcodebuild-active: a UI test is running, so XCTest's own full-screen overlay is allowed
// NM_MAC_UI_APP: full path of the .app under test. Overlaps are judged against that copy's windows.
// Exit codes: 0 clear, 64 no app under test given, 75 authentication window, 76 window list unavailable or a
// hosted unit run without exactly one display, 77 no window of the app under test, 78 only a notification banner
// overlaps the app under test, 79 another higher-layer window does.
// XCTest opens a hosted unit suite's app itself and shows its window only for moments. So the app may have no
// window, and the whole screen below the menu bar is judged instead. The bar is 31 pt high on both test Macs.
let hostedUnit = ProcessInfo.processInfo.environment["NM_MAC_HOSTED_UNIT"] == "1"
let prelaunch = hostedUnit || CommandLine.arguments.dropFirst().contains("--prelaunch")
let xcodebuildActive = CommandLine.arguments.dropFirst().contains("--xcodebuild-active")
let filter: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
guard let windows = CGWindowListCopyWindowInfo(filter, kCGNullWindowID) as? [[String: Any]], !windows.isEmpty
else {
    print("BLOCKED: on-screen window metadata unavailable")
    exit(76)
}

if hostedUnit, NSScreen.screens.count != 1 {
    print("BLOCKED: a hosted unit run needs exactly one display")
    exit(76)
}

func windowBounds(_ window: [String: Any]) -> CGRect? {
    guard let dictionary = window[kCGWindowBounds as String] as? NSDictionary
    else { return nil }
    return CGRect(dictionaryRepresentation: dictionary)
}

let display = CGDisplayBounds(CGMainDisplayID())
let menuBand = CGRect(x: display.minX, y: display.minY, width: display.width, height: 200)
let menuOwners: Set<String> = ["MenuBarAgent", "Control Center", "SystemUIServer"]
guard let testAppPath = ProcessInfo.processInfo.environment["NM_MAC_UI_APP"], !testAppPath.isEmpty
else {
    print("BLOCKED: NM_MAC_UI_APP is not set")
    exit(64)
}

let testAppURL = URL(fileURLWithPath: testAppPath).resolvingSymlinksInPath()
let testPIDs = Set(NSWorkspace.shared.runningApplications
    .filter { $0.bundleURL?.resolvingSymlinksInPath().path == testAppURL.path }
    .map { Int($0.processIdentifier) })
func belongsToTestApp(_ window: [String: Any]) -> Bool {
    guard let pid = window[kCGWindowOwnerPID as String] as? Int
    else { return false }
    return testPIDs.contains(pid)
}

let authenticationOwners: Set<String> = ["SecurityAgent", "coreautha", "CoreAuthUI"]
for window in windows {
    let owner = window[kCGWindowOwnerName as String] as? String ?? ""
    if authenticationOwners.contains(owner) {
        print("BLOCKED: authentication window (\(owner), layer=\(window[kCGWindowLayer as String] as? Int ?? -1))")
        exit(75)
    }
}

let testAppWindows = windows.filter(belongsToTestApp)
let testAppBounds = testAppWindows.compactMap(windowBounds)
guard prelaunch || (!testAppBounds.isEmpty && testAppBounds.count == testAppWindows.count)
else {
    print("No verified on-screen window of \(testAppPath) yet")
    exit(77)
}

let guardedBounds = testAppBounds + (hostedUnit ? [display.divided(atDistance: 31, from: .minYEdge).remainder] : [])
var blocked = false
var bannerOverlaps = false
var automationOverlays = 0
for window in windows {
    let owner = window[kCGWindowOwnerName as String] as? String ?? "(unknown owner)"
    let layer = window[kCGWindowLayer as String] as? Int ?? -1
    guard let bounds = windowBounds(window), !bounds.isNull, !bounds.isEmpty
    else {
        print("Window bounds unavailable: \(owner), layer=\(layer)")
        continue
    }
    if layer == 0, !belongsToTestApp(window) {
        print("Allowed ordinary app window: \(owner), layer=\(layer), bounds=\(bounds)")
        continue
    }
    let title = window[kCGWindowName as String] as? String ?? ""
    let detail = "\(owner), layer=\(layer), bounds=\(bounds), title=\(title.isEmpty ? "unreadable" : "readable")"
    if belongsToTestApp(window) {
        print("App under test window: \(detail)")
    } else if owner == "Window Server", layer == Int(CGWindowLevelForKey(.mainMenuWindow)), title == "Menubar" {
        print("Allowed: \(detail)")
    } else if owner == "Dock", layer == Int(CGWindowLevelForKey(.dockWindow)), bounds == display {
        print("Allowed: \(detail)")
    } else if xcodebuildActive, owner == "AutomationModeUI", layer == 1000,
              bounds == display, title.isEmpty, automationOverlays == 0 {
        automationOverlays += 1
        print("Allowed XCTest-time AutomationModeUI overlay: \(detail)")
    } else if menuOwners.contains(owner), menuBand.contains(bounds),
              bounds.width < 500, bounds.height < 400 {
        print("Allowed small system menu-bar window: \(detail)")
    } else if layer > 0, guardedBounds.contains(where: { $0.intersects(bounds) }) {
        print("Overlapping higher-layer window: \(detail)")
        // Notification Center has a window at layer 23, as big as the screen, only while its panel is open or a
        // notification shows: about 5 s for a banner, until someone dismisses it for an alert-style one. Its title
        // cannot be read without Screen Recording access (#796). UserNotificationCenter, despite its name, shows
        // system alerts.
        if owner == "Notification Center" { bannerOverlaps = true } else { blocked = true }
    } else {
        print("Nonblocking window: \(detail)")
    }
}

if blocked { exit(79) }
if bannerOverlaps { exit(78) }
