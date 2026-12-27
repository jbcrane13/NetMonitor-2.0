import AppKit
import NetMonitorCore
import SwiftData
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// A device in each list opens when an assistive client presses it, and keeps its right-click menu (#959).
@Suite("Device row press (#959)", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct DeviceRowPressTests {
    /// In every list's own order, `first` is above `second`. Only `first` has a MAC address, so their menus differ.
    private let first = (name: "First Fixture", address: "192.0.2.81")
    private let second = (name: "Second Fixture", address: "192.0.2.82")

    @Test func pressingTheSecondCardOpensThatDevice() async throws {
        try await withPage(devicesPage("Consumer")) { hosted in
            let row = "devices_card_\(second.address)"
            try await waitForRows("devices_card_", in: hosted)

            press(row, in: hosted)

            try await HostedWindow.waitUntil("a device opens") { hosted.element("deviceDetail_card_header") != nil }
            #expect(hosted.text("deviceDetail_card_header") == second.name)
        }
    }

    @Test func pressingTheSecondTableRowOpensThatDevice() async throws {
        try await withPage(devicesPage("Pro")) { hosted in
            try await waitForRows("devices_row_pro", in: hosted)

            press("devices_row_pro\(second.address)", in: hosted)

            try await expectSheetForSecond(in: hosted)
        }
    }

    @Test func pressingTheSecondDashboardRowOpensThatDevice() async throws {
        let panel = NetworkDevicesPanel(networkProfileID: nil).defaultAppStorage(InMemoryDefaults())
        try await withPage(panel) { hosted in
            try await waitForRows("networkDevicesPanel_row_", in: hosted)

            press("networkDevicesPanel_row_\(second.address)", in: hosted)

            try await expectSheetForSecond(in: hosted)
        }
    }

    @Test(arguments: [("Consumer", "devices_card_"), ("Pro", "devices_row_pro")])
    func rightClickingTheSecondRowGivesItsMenuAndOpensNothing(mode: String, row: String) async throws {
        try await withPage(devicesPage(mode)) { hosted in
            try await waitForRows(row, in: hosted)

            let menu = try rightClickMenu(on: row + second.address, in: hosted)
            #expect(menu.contains("Copy IP Address"))
            #expect(menu.contains("Ping Device"))
            #expect(!menu.contains("Copy MAC Address"), "the first device's menu")
            #expect(try rightClickMenu(on: row + first.address, in: hosted).contains("Copy MAC Address"))

            #expect(hosted.element("deviceDetail_card_header") == nil)
            #expect(hosted.window.attachedSheet == nil)
        }
    }

    // MARK: - Pages

    private func devicesPage(_ mode: String) -> some View {
        let preferences = InMemoryDefaults()
        preferences.set(mode, forKey: "netmonitor.devices.viewMode")
        return DevicesView().defaultAppStorage(preferences)
    }

    /// Without a discovery coordinator, so an opened device looks nothing up on the network.
    private func withPage(_ page: some View, _ body: (HostedWindow) async throws -> Void) async throws {
        let (store, _) = try DeviceDiscoveryCoordinatorReconcileTests().makeStore()
        HostedPageStores.keep(store)
        for (device, mac, age) in [(first, "02:00:00:00:00:81", 0.0), (second, "", 60)] {
            let row = LocalDevice(ipAddress: device.address, macAddress: mac, customName: device.name)
            row.lastSeen = Date(timeIntervalSinceNow: -age)
            store.mainContext.insert(row)
        }
        try store.mainContext.save()
        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let hosted = HostedWindow()
        defer { hosted.close() }
        hosted.show(page.modelContainer(store))
        try await body(hosted)
    }

    private func waitForRows(_ row: String, in hosted: HostedWindow) async throws {
        try await HostedWindow.waitUntil("both rows show") {
            guard let top = frame(of: row + first.address, in: hosted), let bottom = frame(of: row + second.address, in: hosted) else { return false }
            return top.midY > bottom.midY
        }
    }

    private func expectSheetForSecond(in hosted: HostedWindow) async throws {
        try await HostedWindow.waitUntil("the device's sheet says its name") {
            hosted.window.attachedSheet.map { texts(in: $0).contains(second.name) } == true
        }
        #expect(hosted.window.attachedSheet.map { texts(in: $0).contains(first.name) } == false)
    }

    // MARK: - Acting on a row

    private func press(_ identifier: String, in hosted: HostedWindow) {
        _ = hosted.element(identifier)?.perform(NSSelectorFromString("accessibilityPerformPress"))
    }

    /// The titles in the menu a right-click on this row brings up. The menu itself isn't shown.
    private func rightClickMenu(on identifier: String, in hosted: HostedWindow) throws -> [String] {
        let row = try #require(frame(of: identifier, in: hosted))
        let point = hosted.window.convertPoint(fromScreen: NSPoint(x: row.midX, y: row.midY))
        let click = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: hosted.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        var view = hosted.window.contentView?.superview?.hitTest(point)
        while let current = view {
            if let menu = current.menu(for: click) {
                menu.delegate?.menuNeedsUpdate?(menu)
                return menu.items.map(\.title)
            }
            view = current.superview
        }
        return []
    }

    /// Where the row is on screen, as it tells an assistive client.
    private func frame(of identifier: String, in hosted: HostedWindow) -> NSRect? {
        (hosted.element(identifier) as? any NSAccessibilityElementProtocol)?.accessibilityFrame()
    }

    private func texts(in window: NSWindow) -> [String] {
        var queue: [Any] = [window]
        var visited = Set<ObjectIdentifier>()
        var found: [String] = []
        while let next = queue.popLast() {
            guard let object = next as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { continue }
            found += ["accessibilityValue", "accessibilityLabel"].compactMap { read($0, of: object) as? String }
            queue += read("accessibilityChildren", of: object) as? [Any] ?? []
            queue += (object as? NSView)?.subviews ?? []
        }
        return found
    }

    private func read(_ name: String, of object: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }
}
