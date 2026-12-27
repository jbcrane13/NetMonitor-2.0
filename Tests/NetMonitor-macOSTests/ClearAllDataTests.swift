import AppKit
import NetMonitorCore
import SwiftData
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// Settings > Data > "Clear All Data…" on a saved store (#952): the real page, its real button and
/// dialog, the app's schema in a file in a temporary folder.
@Suite("Clear All Data on a saved store (#952)", .serialized)
@MainActor
struct ClearAllDataTests {
    private struct Left: Equatable, CustomStringConvertible {
        var targets = 0, measurements = 0, devices = 0, sessions = 0
        var description: String { "targets \(targets), measurements \(measurements), devices \(devices), sessions \(sessions)" }
    }

    /// The control: with nothing measured, the same press empties the store.
    @Test func clearEmptiesAStoreWithNoMeasurements() async throws {
        #expect(try await pressClear(measurements: 0) == Left())
    }

    @Test func clearEmptiesAStoreWithAMeasurement() async throws {
        #expect(try await pressClear(measurements: 1) == Left())
    }

    private func pressClear(measurements: Int) async throws -> Left {
        // A clear that succeeds also resets scan history and suggestions in the app's defaults.
        let domain = try #require(Bundle.main.bundleIdentifier)
        let defaults = UserDefaults.standard.persistentDomain(forName: domain)
        let folder = FileManager.default.temporaryDirectory.appending(path: "ClearAllDataTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let launch = try MacPersistence.makeOutcome(storeURL: folder.appending(path: "rows.store"), inMemory: false)
        try #require(!launch.isDegraded)
        let container = launch.store

        let seed = ModelContext(container)
        let target = NetworkTarget(name: "Gateway", host: "192.168.77.1", targetProtocol: .icmp)
        seed.insert(target)
        for _ in 0..<measurements {
            target.measurements.append(TargetMeasurement(latency: 4, isReachable: true))
        }
        seed.insert(LocalDevice(ipAddress: "192.168.77.40", macAddress: "02:00:00:77:00:40"))
        seed.insert(SessionRecord())
        try seed.save()
        try #require(try left(in: container) == Left(targets: 1, measurements: measurements, devices: 1, sessions: 1))

        // SwiftUI answers an assistive client's press only once one has asked, as in the other page tests.
        readAsAssistiveClient(true)
        let hosted = HostedWindow()
        defer {
            readAsAssistiveClient(false)
            hosted.close()
            UserDefaults.standard.setPersistentDomain(defaults ?? [:], forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        hosted.show(DataSettingsView().modelContainer(container))
        try await HostedWindow.waitUntil("Clear All Data is on screen") { hosted.control("settings_button_clearData") != nil }
        let button = try #require(hosted.control("settings_button_clearData"))
        print("PRESS \(type(of: button)) took: \(press(button))")
        try await HostedWindow.waitUntil("the dialog is up") { hosted.window.attachedSheet != nil }
        try #require(hosted.pressInDialog("Clear"))
        try await HostedWindow.waitUntil("the dialog is gone") { hosted.window.attachedSheet == nil }
        // A failed clear shows nothing, so there is nothing to wait for but time.
        try await Task.sleep(for: .seconds(2))
        let after = try left(in: container)
        print("LEFT with \(measurements) measurements: \(after)")
        return after
    }

    /// The action answers with a Bool, which `perform(_:)` can't return.
    private func press(_ element: NSObject) -> Bool {
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard element.responds(to: selector), let action = element.method(for: selector) else { return false }
        return unsafeBitCast(action, to: Press.self)(element, selector)
    }

    private func readAsAssistiveClient(_ on: Bool) {
        NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: on as NSNumber, with: "AXEnhancedUserInterface"
        )
    }

    private func left(in container: ModelContainer) throws -> Left {
        let context = ModelContext(container)
        return try Left(
            targets: context.fetchCount(FetchDescriptor<NetworkTarget>()),
            measurements: context.fetchCount(FetchDescriptor<TargetMeasurement>()),
            devices: context.fetchCount(FetchDescriptor<LocalDevice>()),
            sessions: context.fetchCount(FetchDescriptor<SessionRecord>())
        )
    }
}

extension HostedWindow {
    fileprivate func control(_ identifier: String) -> NSObject? {
        var queue: [Any] = [window]
        var visited = Set<ObjectIdentifier>()
        while let next = queue.popLast() {
            guard let object = next as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { continue }
            func value(_ name: String) -> Any? {
                let selector = NSSelectorFromString(name)
                return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
            }
            if value("accessibilityIdentifier") as? String == identifier {
                return object
            }
            queue += value("accessibilityChildren") as? [Any] ?? []
            queue += (object as? NSView)?.subviews ?? []
        }
        return nil
    }
}
