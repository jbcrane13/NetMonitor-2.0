import AppKit
import ApplicationServices

// Drives the running NetMonitor-macOS app through the Accessibility API, by accessibility
// identifier, and captures only its window. Build: swiftc -O scripts/ax/axdrive.swift -o <out>. Usage:
//   axdrive press <id> | click <id> | type <id> <text> | wait <id> <seconds> | gone <id> <seconds>
//   axdrive pressonly <id>  (press without the mouse click that press falls back on)
//   axdrive clickown <id>  (click, but only while the app's own window is in front at that point)
//   axdrive capture <file.png> | ids | value <id> | menu <menu item title>
//   axdrive menutitles <menu bar title>  (opens that menu, prints its items' titles, closes it)
//   axdrive text <substring> <seconds> | notext <substring> <seconds>  (any element's value, title or description)
//   axdrive textin <id> <substring> <seconds> | notextin <id> <substring> <seconds>  (only in elements
//                                            carrying <id> and their descendants, such as one card)
//   axdrive capture-element <id> <file.png>  (only that element's frame on screen)
//   axdrive pressin <id> <title>  (presses the descendant of <id> titled <title>, such as a picker segment)
//   axdrive key down|up|left|right|esc|1-4|k [cmd] | selected <id>  (a key press; the AX selected state of a row)
//   axdrive quit  (⌘Q-style quit; wait reopens the app when it launched without a window). Both need
//                AX_PID; every command refuses an installed copy and fails if a second copy of the build runs.
//   axdrive frame <id>  (x y width height in points, relative to the app window)
//   axdrive capture-in <id> <file.png>  (the app window only, cropped to that element; no other window shows)
//   axdrive capture-union <file.png> <id>...  (the app window only, cropped to every element carrying any of
//                                            the ids, for content macOS 27 stamps one identifier across)
//   axdrive clickat <id> <dx> <dy>  (clicks that far from the element's top-left corner)
//   axdrive scroll <id> <lines>  (mouse-wheel scrolls the view under <id>; negative is down)
//   axdrive resize <width> <height>  (moves the app's main window to the main display's top left and
//                                     resizes it, such as to fit a wide table)
//   axdrive typefield <id> <text>  (types into the first text field with or inside <id>, for a container
//                                  whose identifier macOS 27 stamps over its children's)
let args = CommandLine.arguments
guard args.count >= 2 else { print("usage")
exit(2)
}

let bundleID = "com.netmonitor.NetMonitor"
let axPID = ProcessInfo.processInfo.environment["AX_PID"].flatMap(pid_t.init)

/// Whether `url` is an installed copy (in /Applications or ~/Applications), which the driver never acts on.
func isInstalled(_ url: URL?) -> Bool {
    guard let path = url?.resolvingSymlinksInPath().path else { return false }
    return ["/Applications/", NSHomeDirectory() + "/Applications/"].contains { path.hasPrefix($0) }
}

// AX_PID picks one process, so the driver never touches another copy of the app (such as the
// installed one) that shares the bundle identifier. Whichever process is picked, an installed copy
// stops the driver before it acts.
func app() -> NSRunningApplication? {
    let running = axPID.map { NSRunningApplication(processIdentifier: $0) }
        ?? NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == bundleID && !isInstalled($0.bundleURL) }
    if let running, isInstalled(running.bundleURL) {
        print("REFUSED: pid \(running.processIdentifier) runs from \(running.bundleURL?.path ?? "?"), an installed copy")
        exit(3)
    }
    return running
}

/// Stops the driver unless AX_PID names the process, for commands that quit or reopen it.
func requirePID(_ command: String) -> pid_t {
    guard let axPID else {
        print("REFUSED: \(command) needs AX_PID, the pid of the Debug app this script launched")
        exit(3)
    }
    return axPID
}

/// Fails loudly if another process runs from the same build as AX_PID, such as a copy started
/// without the script's --uitesting arguments (which would open the real store).
func checkSingleInstance() {
    guard let axPID, let target = NSRunningApplication(processIdentifier: axPID)?.bundleURL?.standardizedFileURL else { return }
    let others = NSWorkspace.shared.runningApplications.filter {
        $0.processIdentifier != axPID && $0.bundleURL?.standardizedFileURL == target
    }
    if !others.isEmpty {
        print("FAIL: a second NetMonitor process runs from \(target.path): pid \(others.map(\.processIdentifier))")
        exit(4)
    }
}

/// Where a search starts: the app's windows, then its other children. The application element's
/// children sometimes include an application element again (seen on macOS 27 under load), which a
/// breadth-first walk follows until its budget runs out without reaching the window, so nested
/// application elements are skipped.
func roots(_ pid: pid_t) -> [AXUIElement] {
    let root = AXUIElementCreateApplication(pid)
    let windows = attr(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
    let others = (attr(root, kAXChildrenAttribute) as? [AXUIElement] ?? []).filter {
        let role = attr($0, kAXRoleAttribute) as? String
        return role != kAXApplicationRole && role != kAXWindowRole
    }
    return windows + others
}

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
}

func find(_ id: String) -> AXUIElement? {
    guard let pid = app()?.processIdentifier else { return nil }
    var queue = roots(pid)
    var seen = 0
    while !queue.isEmpty, seen < 20000 {
        let el = queue.removeFirst()
        seen += 1
        if let ident = attr(el, "AXIdentifier") as? String, ident == id {
            return el
        }
        if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
            queue += children
        }
    }
    return nil
}

/// Every element whose identifier is in `ids`.
func findAll(_ ids: Set<String>) -> [AXUIElement] {
    guard let pid = app()?.processIdentifier else { return [] }
    var queue = roots(pid)
    var found: [AXUIElement] = []
    var seen = 0
    while !queue.isEmpty, seen < 20000 {
        let el = queue.removeFirst()
        seen += 1
        if let ident = attr(el, "AXIdentifier") as? String, ids.contains(ident) {
            found.append(el)
        }
        if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
            queue += children
        }
    }
    return found
}

/// An element's frame on screen, when it has one.
func frame(of el: AXUIElement) -> CGRect? {
    guard let posValue = attr(el, kAXPositionAttribute), let sizeValue = attr(el, kAXSizeAttribute),
          CFGetTypeID(posValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID()
    else { return nil }
    var pos = CGPoint.zero, size = CGSize.zero
    // swiftlint:disable force_cast
    AXValueGetValue(posValue as! AXValue, .cgPoint, &pos)
    AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
    // swiftlint:enable force_cast
    return CGRect(origin: pos, size: size)
}

func menuItem(titled title: String) -> AXUIElement? {
    guard let pid = app()?.processIdentifier else { return nil }
    var queue = roots(pid)
    while !queue.isEmpty {
        let el = queue.removeFirst()
        if attr(el, kAXRoleAttribute) as? String == kAXMenuItemRole, attr(el, kAXTitleAttribute) as? String == title {
            return el
        }
        if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
            queue += children
        }
    }
    return nil
}

func allIDs() -> [String] {
    guard let pid = app()?.processIdentifier else { return [] }
    var queue = roots(pid)
    var ids: [String] = []
    while !queue.isEmpty {
        let el = queue.removeFirst()
        if let ident = attr(el, "AXIdentifier") as? String, !ident.isEmpty {
            ids.append(ident)
        }
        if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
            queue += children
        }
    }
    return ids
}

/// Whether any element's value, title or description contains `text`. For content whose container
/// identifier is stamped over its children's on macOS 27.
func hasText(_ text: String) -> Bool {
    guard let pid = app()?.processIdentifier else { return false }
    var queue = roots(pid)
    var seen = 0
    while !queue.isEmpty, seen < 20000 {
        let el = queue.removeFirst()
        seen += 1
        for name in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
            if let string = attr(el, name) as? String, string.contains(text) {
                return true
            }
        }
        if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
            queue += children
        }
    }
    return false
}

/// Whether an element carrying `id`, or one inside it, shows `text` in its title, value or description.
func hasText(_ text: String, inside id: String) -> Bool {
    var queue = findAll([id])
    while !queue.isEmpty {
        let el = queue.removeFirst()
        for name in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] where (attr(el, name) as? String)?.contains(text) == true {
            return true
        }
        queue += attr(el, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    return false
}

func waitForText(_ text: String, _ seconds: Double, present: Bool, inside id: String? = nil) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if (id.map { hasText(text, inside: $0) } ?? hasText(text)) == present {
            return true
        }
        usleep(300_000)
    }
    return false
}

/// The first descendant of `root` whose title, value or description is exactly `title`.
func descendant(of root: AXUIElement, titled title: String) -> AXUIElement? {
    var queue = attr(root, kAXChildrenAttribute) as? [AXUIElement] ?? []
    while !queue.isEmpty {
        let el = queue.removeFirst()
        for name in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] where attr(el, name) as? String == title {
            return el
        }
        queue += attr(el, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    return nil
}

/// The first text field with identifier `id`, or inside an element with it: macOS 27 stamps a
/// container's identifier over its children's, so the field may carry the container's.
func textField(_ id: String) -> AXUIElement? {
    guard let pid = app()?.processIdentifier else { return nil }
    var queue: [(AXUIElement, Bool)] = roots(pid).map { ($0, false) }
    var seen = 0
    while !queue.isEmpty, seen < 20000 {
        let (el, insideID) = queue.removeFirst()
        seen += 1
        let inside = insideID || attr(el, "AXIdentifier") as? String == id
        if inside, attr(el, kAXRoleAttribute) as? String == kAXTextFieldRole {
            return el
        }
        queue += (attr(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).map { ($0, inside) }
    }
    return nil
}

func center(_ el: AXUIElement) -> CGPoint? {
    guard let posValue = attr(el, kAXPositionAttribute), let sizeValue = attr(el, kAXSizeAttribute),
          CFGetTypeID(posValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID()
    else { return nil }
    var pos = CGPoint.zero, size = CGSize.zero
    // swiftlint:disable force_cast
    AXValueGetValue(posValue as! AXValue, .cgPoint, &pos)
    AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
    // swiftlint:enable force_cast
    return CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)
}

func mouseClick(_ point: CGPoint) {
    let src = CGEventSource(stateID: .hidSystemState)
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(60_000)
    }
}

/// Whether the frontmost window at `point` is the app's, so a click there can't land in another program. Windows as
/// big as the screen, such as the Dock's, are skipped: mac-window-preflight.swift judges those.
func isOwnWindowInFront(at point: CGPoint) -> Bool {
    guard let pid = app()?.processIdentifier,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return false }
    let display = CGDisplayBounds(CGMainDisplayID())
    let front = list.first { window in // front to back
        guard let dictionary = window[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: dictionary) else { return false }
        return bounds.contains(point) && bounds != display
    }
    return front?[kCGWindowOwnerPID as String] as? Int32 == pid
}

func waitFor(_ id: String, _ seconds: Double, present: Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if (find(id) != nil) == present {
            return true
        }
        usleep(300_000)
    }
    return false
}

/// A SwiftUI app relaunched after a quit with no window open (macOS restores that) shows only its
/// menu-bar item. If no window appears within a few seconds, send the AX_PID process the reopen
/// event a Dock click sends, which opens one. The app has no File > New Window. The event goes to
/// that pid only: `open <bundle>` would launch a new copy without the script's --uitesting
/// arguments if the process had just exited, and a pid that is gone gets nothing.
func ensureWindow() {
    for _ in 0..<20 where windowID() == nil { usleep(300_000) }
    guard windowID() == nil, app() != nil else { return }
    let reopen = NSAppleEventDescriptor(
        eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication),
        targetDescriptor: NSAppleEventDescriptor(processIdentifier: requirePID("the window reopen")),
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
    )
    do {
        _ = try reopen.sendEvent(options: [.neverInteract, .waitForReply], timeout: 5)
    } catch {
        print("REOPEN FAILED: \(error.localizedDescription)")
    }
    usleep(500_000)
    checkSingleInstance()
}

func windowID() -> CGWindowID? {
    guard let pid = app()?.processIdentifier,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return nil }
    let windows = list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
    let biggest = windows.max { lhs, rhs in
        let ra = lhs[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
        let rb = rhs[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
        return (ra["Width"] ?? 0) * (ra["Height"] ?? 0) < (rb["Width"] ?? 0) * (rb["Height"] ?? 0)
    }
    return (biggest?[kCGWindowNumber as String] as? Int).map { CGWindowID($0) }
}

/// Takes a picture with screencapture and returns it. Without one it stops the driver, so that no flow passes with
/// a missing or empty picture: macOS refuses an SSH session that has no Screen Recording permission.
@discardableResult
func screencapture(_ options: [String], to path: String) throws -> CGImage {
    // removeItem deletes a whole folder, so one given by mistake stops here.
    var isFolder: ObjCBool = false
    if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue {
        print("NOIMAGE \(path) is a folder")
        exit(1)
    }
    try? FileManager.default.removeItem(atPath: path)
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    task.arguments = options + [path]
    try task.run()
    task.waitUntilExit()
    guard task.terminationStatus == 0,
          let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else {
        try? FileManager.default.removeItem(atPath: path)
        print("NOIMAGE \(path)")
        exit(1)
    }
    return image
}

checkSingleInstance()
// AX_NOACTIVATE=1 leaves the app in the background, such as to capture its unfocused window.
if ProcessInfo.processInfo.environment["AX_NOACTIVATE"] == nil {
    app()?.activate()
}

usleep(200_000)
switch args[1] {
case "press":
    guard let el = find(args[2]) else { print("NOTFOUND \(args[2])")
    exit(1)
    }
    if AXUIElementPerformAction(el, kAXPressAction as CFString) != .success, let point = center(el) {
        mouseClick(point)
    }
    print("pressed \(args[2])")
case "click":
    guard let el = find(args[2]), let point = center(el) else { print("NOTFOUND \(args[2])")
    exit(1)
    }
    mouseClick(point)
    print("clicked \(args[2]) at \(point)")
case "pressonly":
    guard let el = find(args[2]), AXUIElementPerformAction(el, kAXPressAction as CFString) == .success else {
        print("NOTPRESSED \(args[2])")
        exit(1)
    }
    print("pressed \(args[2])")
case "clickown":
    guard let el = find(args[2]), let point = center(el) else { print("NOTFOUND \(args[2])")
        exit(1)
    }
    // The activation above can take a moment.
    for _ in 0..<10 where !isOwnWindowInFront(at: point) { usleep(200_000) }
    guard isOwnWindowInFront(at: point) else { print("COVERED \(args[2])")
        exit(1)
    }
    mouseClick(point)
    print("clicked \(args[2]) at \(point)")
case "type", "typefield":
    guard let found = find(args[2]) else { print("NOTFOUND \(args[2])")
    exit(1)
    }
    var el = found
    if args[1] == "typefield" {
        guard let field = textField(args[2]) else { print("NOFIELD \(args[2])")
        exit(1)
        }
        el = field
    }
    AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    if let point = center(el) {
        mouseClick(point)
    }
    usleep(200_000)
    AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, args[3] as CFString)
    // SwiftUI bindings update on typing; nudge with a space + delete so the binding sees a change.
    let src = CGEventSource(stateID: .hidSystemState)
    for (key, _) in [(49, 0), (51, 0)] {
        CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(key), keyDown: true)?.post(tap: .cghidEventTap)
        CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(key), keyDown: false)?.post(tap: .cghidEventTap)
        usleep(80_000)
    }
    print("typed \(args[2])")
case "scroll":
    // Scrolls the view under element <id> by <lines> (negative scrolls down), with the mouse wheel:
    // SwiftUI scroll views don't take AXScrollToVisible.
    guard let el = find(args[2]), let point = center(el) else { print("NOTFOUND \(args[2])")
    exit(1)
    }
    let src = CGEventSource(stateID: .hidSystemState)
    CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(100_000)
    let lines = Int32(args[3]) ?? -10
    for _ in 0 ..< abs(lines) {
        CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1, wheel1: lines < 0 ? -1 : 1, wheel2: 0, wheel3: 0)?
            .post(tap: .cghidEventTap)
        usleep(20_000)
    }
    usleep(500_000)
    print("scrolled \(args[2]) by \(lines)")
case "clickat":
    // Clicks <dx>,<dy> points from the element's top-left corner, for a row whose frame reaches
    // off the window so its centre misses it.
    guard let el = find(args[2]), let rect = frame(of: el) else { print("NOTFOUND \(args[2])")
    exit(1)
    }
    let point = CGPoint(x: rect.minX + (Double(args[3]) ?? 20), y: rect.minY + (Double(args[4]) ?? 10))
    mouseClick(point)
    print("clicked \(args[2]) at \(point) in \(rect)")
case "wait":
    ensureWindow()
    print(waitFor(args[2], Double(args[3]) ?? 10, present: true) ? "found \(args[2])" : "TIMEOUT \(args[2])")
case "quit":
    // Quits the app the way ⌘Q does, with its window open, so the next launch restores the window.
    _ = requirePID("quit")
    guard let running = app() else { print("NOTRUNNING")
        exit(0)
    }
    running.terminate()
    for _ in 0..<50 where !running.isTerminated { usleep(200_000) }
    print(running.isTerminated ? "quit" : "STILLRUNNING")
case "gone":
    print(waitFor(args[2], Double(args[3]) ?? 10, present: false) ? "gone \(args[2])" : "STILL \(args[2])")
case "value":
    if let el = find(args[2]) {
        print(attr(el, kAXValueAttribute) ?? attr(el, kAXTitleAttribute) ?? attr(el, kAXDescriptionAttribute) ?? "nil")
    } else {
        print("NOTFOUND")
    }
case "menutitles":
    // Opens the menu bar menu titled <title> (so AppKit validates its items, such as Undo's action
    // name), prints its items' titles one per line, and closes it.
    guard let pid = app()?.processIdentifier,
          let bar = attr(AXUIElementCreateApplication(pid), kAXMenuBarAttribute).map({ $0 as! AXUIElement }), // swiftlint:disable:this force_cast
          let barItem = (attr(bar, kAXChildrenAttribute) as? [AXUIElement])?.first(where: { attr($0, kAXTitleAttribute) as? String == args[2] })
    else { print("NOTFOUND \(args[2])")
        exit(1)
    }
    AXUIElementPerformAction(barItem, kAXPressAction as CFString)
    usleep(500_000)
    let menu = (attr(barItem, kAXChildrenAttribute) as? [AXUIElement])?.first
    for item in (menu.flatMap { attr($0, kAXChildrenAttribute) as? [AXUIElement] } ?? []) {
        if let title = attr(item, kAXTitleAttribute) as? String, !title.isEmpty {
            print(title)
        }
    }
    AXUIElementPerformAction(menu ?? barItem, kAXCancelAction as CFString)
    let esc = CGEventSource(stateID: .hidSystemState)
    CGEvent(keyboardEventSource: esc, virtualKey: 53, keyDown: true)?.post(tap: .cghidEventTap)
    CGEvent(keyboardEventSource: esc, virtualKey: 53, keyDown: false)?.post(tap: .cghidEventTap)
case "menu":
    guard let el = menuItem(titled: args[2]), AXUIElementPerformAction(el, kAXPressAction as CFString) == .success else {
        print("NOTFOUND \(args[2])")
        exit(1)
    }
    print("pressed menu \(args[2])")
case "text":
    print(waitForText(args[2], Double(args[3]) ?? 10, present: true) ? "found text \(args[2])" : "TIMEOUT text \(args[2])")
case "notext":
    print(waitForText(args[2], Double(args[3]) ?? 10, present: false) ? "no text \(args[2])" : "STILL text \(args[2])")
case "textin":
    print(waitForText(args[3], Double(args[4]) ?? 10, present: true, inside: args[2]) ? "found text \(args[3])" : "TIMEOUT text \(args[3])")
case "notextin":
    print(waitForText(args[3], Double(args[4]) ?? 10, present: false, inside: args[2]) ? "no text \(args[3])" : "STILL text \(args[3])")
case "capture-element":
    guard let el = find(args[2]), let posValue = attr(el, kAXPositionAttribute), let sizeValue = attr(el, kAXSizeAttribute),
          CFGetTypeID(posValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID()
    else { print("NOTFOUND \(args[2])")
        exit(1)
    }
    var pos = CGPoint.zero, size = CGSize.zero
    // swiftlint:disable force_cast
    AXValueGetValue(posValue as! AXValue, .cgPoint, &pos)
    AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
    // swiftlint:enable force_cast
    try screencapture(["-x", "-R\(Int(pos.x)),\(Int(pos.y)),\(Int(size.width)),\(Int(size.height))"], to: args[3])
    print("captured \(args[2]) to \(args[3])")
case "pressin":
    guard let root = find(args[2]), let el = descendant(of: root, titled: args[3]) else {
        print("NOTFOUND \(args[3]) in \(args[2])")
        exit(1)
    }
    if AXUIElementPerformAction(el, kAXPressAction as CFString) != .success, let point = center(el) {
        mouseClick(point)
    }
    print("pressed \(args[3]) in \(args[2])")
case "key":
    // key down|up|left|right|<digit>|k [cmd]  presses an arrow key, or a character key with ⌘.
    let codes = ["down": 125, "up": 126, "left": 123, "right": 124, "1": 18, "2": 19, "3": 20, "4": 21, "k": 40, "esc": 53]
    guard let code = codes[args[2]] else { print("unknown key")
        exit(2)
    }
    let source = CGEventSource(stateID: .hidSystemState)
    usleep(600_000) // let the activation above finish, so the key reaches the app
    for down in [true, false] {
        usleep(80_000)
        let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
        if args.count > 3, args[3] == "cmd" {
            event?.flags = .maskCommand
        }
        event?.post(tap: .cghidEventTap)
    }
case "selected":
    // Prints the AX selected state of <id> or the nearest ancestor that has one (the row).
    guard var el = find(args[2]) else { print("NOTFOUND \(args[2])")
        exit(1)
    }
    for _ in 0..<8 {
        if let value = attr(el, kAXSelectedAttribute) as? Bool {
            print("selected=\(value)")
            exit(0)
        }
        guard let parent = attr(el, kAXParentAttribute) else { break }
        el = parent as! AXUIElement // swiftlint:disable:this force_cast
    }
    print("no selected attribute")
case "frame":
    // Prints the element's frame in points relative to the app window: x y width height.
    guard let el = find(args[2]), let rect = frame(of: el), let wid = windowID(),
          let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]])?.first,
          let bounds = info[kCGWindowBounds as String] as? [String: CGFloat]
    else { print("NOTFOUND \(args[2])")
        exit(1)
    }
    print(Int(rect.origin.x - (bounds["X"] ?? 0)), Int(rect.origin.y - (bounds["Y"] ?? 0)), Int(rect.width), Int(rect.height))
case "capture-in":
    guard let el = find(args[2]), let posValue = attr(el, kAXPositionAttribute), let sizeValue = attr(el, kAXSizeAttribute),
          CFGetTypeID(posValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID(), let wid = windowID(),
          let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]])?.first,
          let bounds = info[kCGWindowBounds as String] as? [String: CGFloat]
    else { print("NOTFOUND \(args[2])")
        exit(1)
    }
    var pos = CGPoint.zero, size = CGSize.zero
    // swiftlint:disable force_cast
    AXValueGetValue(posValue as! AXValue, .cgPoint, &pos)
    AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
    // swiftlint:enable force_cast
    let full = args[3] + ".window.png"
    let image = try screencapture(["-x", "-o", "-l\(wid)"], to: full)
    let scale = CGFloat(image.width) / (bounds["Width"] ?? 1)
    let rect = CGRect(x: (pos.x - (bounds["X"] ?? 0)) * scale, y: (pos.y - (bounds["Y"] ?? 0)) * scale,
                      width: size.width * scale, height: size.height * scale)
    guard let cropped = image.cropping(to: rect),
          let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[3]) as CFURL, "public.png" as CFString, 1, nil)
    else { print("NOCROP")
        exit(1)
    }
    CGImageDestinationAddImage(dest, cropped, nil)
    try? FileManager.default.removeItem(atPath: full)
    guard CGImageDestinationFinalize(dest) else { print("NOWRITE \(args[3])")
        exit(1)
    }
    print("captured \(args[2]) to \(args[3])")
case "capture-union":
    let frames = findAll(Set(args.dropFirst(3))).compactMap(frame(of:)).filter { $0.width > 0 && $0.height > 0 }
    guard let union = frames.first.map({ frames.dropFirst().reduce($0) { $0.union($1) } }), let wid = windowID(),
          let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]])?.first,
          let bounds = info[kCGWindowBounds as String] as? [String: CGFloat]
    else { print("NOTFOUND \(args.dropFirst(3).joined(separator: " "))")
        exit(1)
    }
    let full = args[2] + ".window.png"
    let image = try screencapture(["-x", "-o", "-l\(wid)"], to: full)
    let scale = CGFloat(image.width) / (bounds["Width"] ?? 1)
    let rect = CGRect(x: (union.minX - (bounds["X"] ?? 0)) * scale, y: (union.minY - (bounds["Y"] ?? 0)) * scale,
                      width: union.width * scale, height: union.height * scale)
    guard let cropped = image.cropping(to: rect),
          let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[2]) as CFURL, "public.png" as CFString, 1, nil)
    else { print("NOCROP")
        exit(1)
    }
    CGImageDestinationAddImage(dest, cropped, nil)
    try? FileManager.default.removeItem(atPath: full)
    guard CGImageDestinationFinalize(dest) else { print("NOWRITE \(args[2])")
        exit(1)
    }
    print("captured \(frames.count) elements to \(args[2])")
case "ids":
    print(allIDs().joined(separator: "\n"))
case "resize":
    guard let pid = app()?.processIdentifier,
          let window = attr(AXUIElementCreateApplication(pid), kAXMainWindowAttribute) as! AXUIElement?, // swiftlint:disable:this force_cast
          let width = Double(args[2]), let height = Double(args[3])
    else { print("NOWINDOW")
        exit(1)
    }
    var origin = CGPoint(x: 0, y: 30)
    if let position = AXValueCreate(.cgPoint, &origin) {
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
    }
    var size = CGSize(width: width, height: height)
    guard let value = AXValueCreate(.cgSize, &size),
          AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success
    else { print("NORESIZE")
        exit(1)
    }
    print("resized to \(args[2])x\(args[3])")
case "capture":
    guard let wid = windowID() else { print("NOWINDOW")
    exit(1)
    }
    try screencapture(["-x", "-o", "-l\(wid)"], to: args[2])
    print("captured \(args[2])")
default:
    print("unknown")
}
