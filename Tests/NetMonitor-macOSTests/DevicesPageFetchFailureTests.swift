import Testing
import AppKit
import ApplicationServices
import Foundation
import NetworkScanKit
@testable import NetMonitorCore
import SwiftData
import SwiftUI
@testable import NetMonitor_macOS

@Suite("Mac Devices page fetch failures (#681)", .serialized)
@MainActor
struct DevicesPageFetchFailureTests {
    @Test(arguments: ["Consumer", "Pro"])
    func aFailedFetchReplacesTheEmptyStateWithRetry(mode: String) async throws {
        let context = try DeviceReadFixture.corruptedContext()
        let preferences = InMemoryDefaults()
        preferences.set(mode, forKey: "netmonitor.devices.viewMode")
        let hosted = makeHostedWindow()
        defer { hosted.close() }
        hosted.show(DevicesView().environment(\.modelContext, context).defaultAppStorage(preferences))
        try await waitForElement("devices_error_loadFailed", in: hosted)
        try await waitForElement("cardError_button_retry", in: hosted)
        try await waitForElement("devices_label_empty", in: hosted, present: false)
        #expect(!hosted.window.isKeyWindow)
        if ProcessInfo.processInfo.environment["NETMONITOR_681_RENDER_EVIDENCE"] == "1" {
            try recordErrorWindow(hosted)
        }
    }

    @Test(arguments: ["Consumer", "Pro"])
    func aFailedFetchDuringAScanKeepsTheCountAndStopButton(mode: String) async throws {
        let (store, scanContext) = try DeviceDiscoveryCoordinatorReconcileTests().makeStore()
        HostedPageStores.keep(store)
        let (held, release) = AsyncStream<Void>.makeStream()
        let coordinator = DeviceDiscoveryCoordinator(
            modelContext: scanContext,
            bonjourScanner: BonjourDiscoveryService(makeBrowser: { _, _ in NoOpScanBrowser() }),
            networkProfileManager: NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [] }),
            localInterfaces: { [("en1", "192.0.2.10")] },
            pipelineFactory: { _ in
                let phase = DeviceDiscoveryCoordinatorIdentityTests.FixturePhase(devices: {
                    for await _ in held {}
                    return []
                })
                return ScanPipeline(steps: [.init(phases: [phase], concurrent: false)])
            },
            scanHistory: .forTesting(), dispatcher: DeviceEventDispatcher(), joinClock: .forTests, gatewayIP: { nil }
        )
        defer {
            coordinator.stopScan()
            release.finish()
        }
        try #require(coordinator.startScan(countsTowardReviewPrompt: false))

        let faults = DeviceReadFaults()
        faults.mode = .all
        let context = try DeviceReadFixture.makeContainer(network: nil, faults: faults).mainContext
        let preferences = InMemoryDefaults()
        preferences.set(mode, forKey: "netmonitor.devices.viewMode")
        let hosted = makeHostedWindow()
        defer { hosted.close() }
        hosted.show(DevicesView().environment(\.modelContext, context).environment(coordinator).defaultAppStorage(preferences))

        try await HostedWindow.waitUntil("The failed read is reflected in the scanning Devices page") {
            faults.counts.failed > 0 && (hasElement("devices_label_count", in: hosted) || hasElement("devices_error_loadFailed", in: hosted))
        }
        try #require(coordinator.isScanning)
        #expect(hasElement("devices_label_count", in: hosted))
        #expect(!hasElement("devices_error_loadFailed", in: hosted))
        try await waitForElement("devices_button_stopScan", in: hosted)
    }

    @Test func retryReloadsTheSameStoreOnceItRecovers() async throws {
        let faults = DeviceReadFaults()
        let store = try DeviceReadFixture.makeContainer(network: nil, faults: faults)
        let context = store.mainContext
        let address = "192.0.2.82"
        context.insert(LocalDevice(ipAddress: address, macAddress: "02:00:00:00:00:82", customName: "Restored Fixture"))
        try context.save()
        faults.mode = .all
        let hosted = makeHostedWindow()
        defer { hosted.close() }
        hosted.show(DevicesView().environment(\.modelContext, context).defaultAppStorage(InMemoryDefaults()))
        try await waitForElement("devices_error_loadFailed", in: hosted)
        try #require(faults.counts.failed > 0)
        faults.mode = .none
        let successes = faults.counts.succeeded
        let retryID = "cardError_button_retry"
        try await waitForElement(retryID, in: hosted)
        let button = element(retryID, in: hosted) as? any NSAccessibilityProtocol
        if button?.accessibilityPerformPress() != true {
            let pressed = HostedWindowAccessibility.press(retryID, window: hosted.window.title)
            try #require(pressed)
        }
        try await waitForElement("devices_card_\(address)", in: hosted)
        #expect(faults.counts.succeeded > successes)
        try await waitForElement("devices_error_loadFailed", in: hosted, present: false)
        #expect(!hosted.window.isKeyWindow)
    }

    private func makeHostedWindow() -> HostedWindow {
        let hosted = HostedWindow()
        hosted.window.title = "Devices fetch test \(UUID())"
        return hosted
    }

    private func hasElement(_ id: String, in hosted: HostedWindow) -> Bool {
        element(id, in: hosted) != nil || HostedWindowAccessibility.contains(id, window: hosted.window.title)
    }

    private func waitForElement(_ id: String, in hosted: HostedWindow, present: Bool = true) async throws {
        let deadline = ContinuousClock.now + stallTolerance
        repeat {
            if hasElement(id, in: hosted) == present { return }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        Issue.record("Unexpected visibility for \(id), expected present=\(present), AX trusted=\(AXIsProcessTrusted())")
        throw FixtureError.accessibilityStateMissing
    }

    private enum FixtureError: Error { case accessibilityStateMissing }

    private func recordErrorWindow(_ hosted: HostedWindow) throws {
        let root = try #require(hosted.window.contentView)
        root.layoutSubtreeIfNeeded()
        let bitmap = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        Attachment.record(Array(png), named: "681-mac-device-fetch-error.png")
    }

    private func element(_ id: String, in hosted: HostedWindow) -> NSObject? {
        var visited: Set<ObjectIdentifier> = []
        func find(_ node: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(node)).inserted else { return nil }
            let identifier = NSSelectorFromString("accessibilityIdentifier")
            if node.responds(to: identifier),
               node.perform(identifier)?.takeUnretainedValue() as? String == id {
                return node
            }
            let legacyAttribute = NSSelectorFromString("accessibilityAttributeValue:")
            if node.responds(to: legacyAttribute),
               node.perform(legacyAttribute, with: NSAccessibility.Attribute.identifier.rawValue)?.takeUnretainedValue() as? String == id {
                return node
            }
            for name in ["accessibilityChildren", "accessibilityChildrenInNavigationOrder", "accessibilityContents"] {
                let children = NSSelectorFromString(name)
                if node.responds(to: children),
                   let elements = node.perform(children)?.takeUnretainedValue() as? [NSObject] {
                    for child in elements {
                        if let match = find(child) { return match }
                    }
                }
            }
            if node.responds(to: legacyAttribute),
               let elements = node.perform(legacyAttribute, with: NSAccessibility.Attribute.children.rawValue)?.takeUnretainedValue() as? [NSObject] {
                for child in elements {
                    if let match = find(child) { return match }
                }
            }
            for child in (node as? NSView)?.subviews ?? [] {
                if let match = find(child) { return match }
            }
            return nil
        }
        return hosted.window.contentView.flatMap(find) ?? find(hosted.window)
    }

}

/// Queries only the test process's named window without requesting Accessibility permission.
/// AX actions against this process call the SwiftUI button synchronously on the caller's thread.
@MainActor
private enum HostedWindowAccessibility {
    static func contains(_ id: String, window title: String) -> Bool {
        node(id, inWindow: title) != nil
    }

    static func press(_ id: String, window title: String) -> Bool {
        guard let node = node(id, inWindow: title) else { return false }
        return AXUIElementPerformAction(node, kAXPressAction as CFString) == .success
    }

    private static func node(_ id: String, inWindow title: String) -> AXUIElement? {
        let owner = AXUIElementCreateApplication(getpid())
        AXUIElementSetMessagingTimeout(owner, 1)
        let windows: [AXUIElement] = attribute(kAXWindowsAttribute, of: owner) ?? []
        guard let window = windows.first(where: { attribute(kAXTitleAttribute, of: $0) as String? == title }) else {
            return nil
        }
        var visited: Set<CFHashCode> = []
        func find(_ element: AXUIElement) -> AXUIElement? {
            guard visited.insert(CFHash(element)).inserted else { return nil }
            if attribute(kAXIdentifierAttribute, of: element) as String? == id { return element }
            let children: [AXUIElement] = attribute(kAXChildrenAttribute, of: element) ?? []
            for child in children {
                if let match = find(child) { return match }
            }
            return nil
        }
        return find(window)
    }

    private static func attribute<T>(_ key: String, of object: AXUIElement) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(object, key as CFString, &value) == .success else { return nil }
        return value as? T
    }
}
