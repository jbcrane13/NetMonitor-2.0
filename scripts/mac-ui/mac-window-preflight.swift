import AppKit
import CoreGraphics
import Darwin
import Foundation

let prelaunch = CommandLine.arguments.dropFirst().contains("--prelaunch")
let xcodebuildActive = CommandLine.arguments.dropFirst().contains("--xcodebuild-active")
let filter: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
guard let windows = CGWindowListCopyWindowInfo(filter, kCGNullWindowID) as? [[String: Any]], !windows.isEmpty else {
    print("BLOCKED: on-screen window metadata unavailable")
    exit(76)
}

func windowBounds(_ window: [String: Any]) -> CGRect? {
    guard let dictionary = window[kCGWindowBounds as String] as? NSDictionary else { return nil }
    return CGRect(dictionaryRepresentation: dictionary)
}

let display = CGDisplayBounds(CGMainDisplayID())
let menuBand = CGRect(x: display.minX, y: display.minY, width: display.width, height: 200)
let menuOwners: Set<String> = ["MenuBarAgent", "Control Center", "SystemUIServer"]
let testBundleID = "com.netmonitor.NetMonitor.xcuitest"
let testPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: testBundleID).map { Int($0.processIdentifier) })
func belongsToTestApp(_ window: [String: Any]) -> Bool {
    guard let pid = window[kCGWindowOwnerPID as String] as? Int else { return false }
    return testPIDs.contains(pid)
}

let monitorWindows = windows.filter(belongsToTestApp)
let monitorBounds = monitorWindows.compactMap(windowBounds)
guard prelaunch || (!monitorBounds.isEmpty && monitorBounds.count == monitorWindows.count) else {
    print("No verified on-screen NetMonitor test window yet")
    exit(77)
}

var blocked = false
var automationOverlays = 0
var notificationShelves = 0
let authenticationOwners: Set<String> = ["SecurityAgent", "coreautha", "CoreAuthUI"]
for window in windows {
    let owner = window[kCGWindowOwnerName as String] as? String ?? "(unknown owner)"
    let layer = window[kCGWindowLayer as String] as? Int ?? -1
    if authenticationOwners.contains(owner) {
        print("BLOCKED: authentication window (\(owner), layer=\(layer))")
        exit(75)
    }
    guard let bounds = windowBounds(window), !bounds.isNull, !bounds.isEmpty else {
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
        print("NetMonitor test app window: \(detail)")
    } else if owner == "Window Server", layer == Int(CGWindowLevelForKey(.mainMenuWindow)), title == "Menubar" {
        print("Allowed: \(detail)")
    } else if owner == "Dock", layer == Int(CGWindowLevelForKey(.dockWindow)), bounds == display {
        print("Allowed: \(detail)")
    } else if xcodebuildActive, owner == "AutomationModeUI", layer == 1000,
              bounds == display, bounds.size == CGSize(width: 3440, height: 1440),
              title.isEmpty, automationOverlays == 0 {
        automationOverlays += 1
        print("Allowed XCTest-time AutomationModeUI overlay: \(detail)")
    } else if owner == "Notification Center", layer == 23, bounds == display,
              bounds.size == CGSize(width: 3440, height: 1440), title.isEmpty,
              notificationShelves == 0 {
        notificationShelves += 1
        print("Allowed permanent Notification Center host window: \(detail)")
    } else if menuOwners.contains(owner), menuBand.contains(bounds),
              bounds.width < 500, bounds.height < 400 {
        print("Allowed small system menu-bar window: \(detail)")
    } else if layer > 0, monitorBounds.contains(where: { $0.intersects(bounds) }) {
        print("Overlapping higher-layer window: \(detail)")
        blocked = true
    } else {
        print("Nonblocking window: \(detail)")
    }
}

if blocked { exit(79) }
