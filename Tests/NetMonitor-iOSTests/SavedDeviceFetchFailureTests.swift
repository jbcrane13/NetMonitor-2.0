import Testing
import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import SwiftUI
import UIKit
import Vision
@testable import NetMonitor_iOS

@Suite("iPhone Devices list fetch failures (#681)", .serialized)
@MainActor
struct SavedDeviceFetchFailureTests {
    @Test func aCorruptedStoreShowsRetryInsteadOfTheEmptyList() async throws {
        let network = UUID()
        let failed = try DeviceReadFixture.corruptedContext(network: network)
        try await withMountedList(network: network, context: failed, discovered: []) { view, _ in
            let frame = try await waitForRenderedList(view, stage: "initial Retry screen") {
                $0.contains("load devices") || $0.contains("no devices found")
            }
            #expect(frame.text.contains("load devices"))
            #expect(frame.text.contains("retry"))
            #expect(!frame.text.contains("no devices found"))
            // Apart from the title and the error, nothing says "devices". A count would, even with "0 online" misread
            // or the title missed.
            let otherText = frame.text.replacing("local devices", with: "").replacing("load devices", with: "")
            #expect(!otherText.contains("devices"))
            if ProcessInfo.processInfo.environment["NETMONITOR_681_RENDER_EVIDENCE"] == "1" {
                let png = try #require(frame.image.pngData())
                Attachment.record(Array(png), named: "681-ios-device-fetch-error.png")
            }
        }
    }

    @Test func aFailedFetchDoesNotReplaceTheScanCountOrLiveResults() async throws {
        let network = UUID()
        let faults = DeviceReadFaults()
        faults.mode = .all
        let context = try DeviceReadFixture.makeContainer(network: network, faults: faults).mainContext
        let live = DiscoveredDevice(
            ipAddress: "192.0.2.82", hostname: "Fixture Live", vendor: nil, macAddress: nil, latency: nil,
            discoveredAt: .now, source: .local, networkProfileID: network
        )
        try await withMountedList(network: network, context: context, discovered: [], isScanning: true) { view, _ in
            try await waitForFailedRead(faults, after: 0)
            let frame = try await waitForRenderedList(view, stage: "scan-only progress after failed fetch") {
                $0.contains("scanning")
            }
            #expect(Self.hasZeroCount(frame.text))
            #expect(!frame.text.contains("load devices"))
        }
        let failures = faults.counts.failed
        try await withMountedList(network: network, context: context, discovered: [live], isScanning: true) { view, _ in
            try await waitForFailedRead(faults, after: failures)
            let frame = try await waitForRenderedList(view, stage: "live results after failed fetch") {
                $0.contains("fixture live") && $0.contains("scanning")
            }
            #expect(!frame.text.contains("load devices"))
        }
    }

    @Test func aFailedFetchStillShowsMacOnlyDevices() async throws {
        let network = MacInventoryModelTests.home.id
        let fixture = try MacInventoryModelTests().makeFixture()
        fixture.model.refresh()
        try #require(fixture.model.overlay.macOnly.map(\.name) == ["doorbell"])
        let faults = DeviceReadFaults()
        faults.mode = .all
        let context = try DeviceReadFixture.makeContainer(network: network, faults: faults).mainContext
        try await withMountedList(network: network, context: context, discovered: [], inventory: fixture.model) { view, _ in
            try await waitForFailedRead(faults, after: 0)
            let frame = try await waitForRenderedList(view, stage: "Mac-only devices after failed fetch") { $0.contains("doorbell") }
            #expect(frame.text.contains("from your mac"))
            #expect(!frame.text.contains("load devices"))
        }
    }

    @Test func aPartialFailureKeepsTheCountAndPastDevicesToggle() async throws {
        let network = UUID()
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let suite = "SavedDeviceFetchFailureTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let presence = DevicePresenceModel(history: ScanHistory(defaults: defaults), clock: { now })
        let faults = DeviceReadFaults()
        let context = try DeviceReadFixture.makeContainer(network: network, faults: faults).mainContext
        let past = LocalDevice(ipAddress: "192.0.2.88", macAddress: "02:00:00:00:00:88", customName: "Past Fixture", networkProfileID: network)
        past.lastSeen = now - 8 * 86400
        context.insert(past)
        try context.save()
        faults.mode = .unassigned

        try await withMountedList(network: network, context: context, discovered: [], presence: presence) { view, _ in
            try await waitForFailedRead(faults, after: 0)
            let frame = try await waitForRenderedList(view, stage: "past devices after partial fetch failure") {
                $0.contains("show past devices")
            }
            #expect(Self.hasZeroCount(frame.text))
            #expect(!frame.text.contains("past fixture"))
            #expect(!frame.text.contains("load devices"))
        }
    }

    private static func hasZeroCount(_ text: String) -> Bool {
        text.range(of: #"[0o] online.{0,4}[0o] devices"#, options: .regularExpression) != nil
    }

    private func waitForFailedRead(_ faults: DeviceReadFaults, after previous: Int) async throws {
        await waitUntil({ faults.counts.failed > previous }, timeout: stallTolerance)
        try #require(faults.counts.failed > previous)
    }

    @Test func aFailedUnassignedReadKeepsTheSameRowsAsMain() throws {
        let network = UUID()
        let faults = DeviceReadFaults()
        let context = try DeviceReadFixture.makeContainer(network: network, faults: faults).mainContext
        let known = LocalDevice(ipAddress: "192.0.2.91", macAddress: "02:00:00:00:00:91", networkProfileID: network)
        context.insert(known)
        try context.save()
        let readable = try DeviceGroups.recentDevices(in: .network(network), limit: 500, in: context).flatMap(\.members)
        try #require(readable.map(\.id) == [known.id])
        faults.mode = .unassigned

        #expect(throws: DeviceReadFixtureError.self) {
            try DeviceGroups.recentDevices(in: .withoutNetwork, limit: 500, in: context)
        }
        let reported = DeviceGroups.listedRowsWithErrors(network: network, in: context)
        let tolerant = DeviceGroups.listedRows(network: network, limit: 500, in: context)
        #expect(reported.rows.map(\.id) == readable.map(\.id))
        #expect(tolerant.map(\.id) == readable.map(\.id))
        #expect(reported.errors.count == 1)

        let singleScope = DeviceGroups.listedRowsWithErrors(network: network, in: context, includingUnassigned: false)
        #expect(singleScope.rows.map(\.id) == readable.map(\.id))
        #expect(singleScope.errors.isEmpty)
    }

    @Test func retryRecoversTheMountedStore() async throws {
        let network = UUID()
        let faults = DeviceReadFaults()
        let store = try DeviceReadFixture.makeContainer(network: network, faults: faults)
        let context = store.mainContext
        let recovered = LocalDevice(
            ipAddress: "192.0.2.87", macAddress: "02:00:00:00:00:87", customName: "Recovered Fixture", networkProfileID: network
        )
        context.insert(recovered)
        try context.save()
        faults.mode = .all

        let controls = RetryTarget()
        try await withMountedList(network: network, context: context, discovered: [], retryTarget: controls) { _, target in
            let target = try #require(target)
            var inspected: Set<UUID> = []
            var retryActions: [UUID: () -> Void] = [:]

            // SwiftUI can also register the view-mode toolbar button. While the store is still
            // faulted, only Retry causes another failed read. The toolbar uses isolated preferences.
            await waitUntil({
                guard faults.counts.failed > 0 else { return false }
                for (id, action) in target.actions where inspected.insert(id).inserted {
                    let previous = faults.counts.failed
                    action()
                    if faults.counts.failed > previous { retryActions[id] = action }
                }
                return !retryActions.isEmpty
            }, timeout: stallTolerance)
            try #require(retryActions.count == 1)
            let (retryID, retry) = try #require(retryActions.first)

            // Recover through that same mounted Retry action and wait for the actual saved row.
            let successes = faults.counts.succeeded
            faults.mode = .none
            retry()
            let destination = AppDestination.savedDevice(id: recovered.id)
            await waitUntil({
                guard faults.counts.succeeded > successes, target.actions[retryID] == nil else { return false }
                for (id, action) in target.actions where inspected.insert(id).inserted {
                    action()
                }
                return target.presentedDestination != nil
            }, timeout: stallTolerance)
            try #require(faults.counts.succeeded > successes)
            try #require(target.actions[retryID] == nil)
            try #require(target.presentedDestination == destination)
            print("DEVICES IOS RETRY: mounted store recovered and the saved row opened its expected destination")
        }
    }

    @MainActor
    private final class RetryTarget {
        var actions: [UUID: () -> Void] = [:]
        var presentedDestination: AppDestination?
    }

    private struct RetryNavigation<Content: View>: View {
        let content: Content
        let target: RetryTarget

        var body: some View {
            NavigationStack {
                content
                    .toolbar(.hidden, for: .navigationBar)
                    .buttonStyle(MountedActionStyle(target: target))
                    .navigationDestination(for: AppDestination.self) { destination in
                        Text("Saved device destination").onAppear { target.presentedDestination = destination }
                    }
            }
        }
    }

    // Record the actions of the controls mounted in the SwiftUI graph rather than sampling their pixels.
    private struct MountedActionStyle: PrimitiveButtonStyle {
        let target: RetryTarget

        func makeBody(configuration: Configuration) -> some View {
            MountedAction(configuration: configuration, target: target)
        }

        private struct MountedAction: View {
            let configuration: PrimitiveButtonStyleConfiguration
            let target: RetryTarget
            @State private var id = UUID()

            var body: some View {
                configuration.label
                    .onTapGesture(perform: configuration.trigger)
                    .onAppear { target.actions[id] = configuration.trigger }
                    .onDisappear { target.actions[id] = nil }
            }
        }
    }

    private func withMountedList(
        network: UUID, context: ModelContext, discovered: [DiscoveredDevice], isScanning: Bool = false,
        retryTarget: RetryTarget? = nil, inventory: MacInventoryModel? = nil, presence: DevicePresenceModel? = nil,
        check: (UIView, RetryTarget?) async throws -> Void
    ) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        // Its own preferences, so the view mode saved on this simulator can't change what is drawn.
        let suite = "SavedDeviceFetchFailureTests.list.\(UUID())"
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let page = DeviceListView(discoveredDevices: discovered, networkProfile: nil, networkID: network, isScanning: isScanning)
            .defaultAppStorage(preferences)
            .environment(\.modelContext, context)
            .environment(inventory)
            .environment(presence)
        let hosting = UIHostingController(rootView: Group {
            if let retryTarget {
                RetryNavigation(content: page, target: retryTarget)
            } else {
                NavigationStack { page }
            }
        })
        let previousWindow = scene.keyWindow
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }
        try await check(hosting.view, retryTarget)
    }

    private func waitForRenderedList(
        _ view: UIView, stage: String, matching: (String) -> Bool
    ) async throws -> (text: String, image: UIImage) {
        var lastFrame: (text: String, image: UIImage)?
        let deadline = ContinuousClock.now + stallTolerance
        repeat {
            try await Task.sleep(for: .milliseconds(250))
            view.layoutIfNeeded()
            guard !view.bounds.isEmpty else { continue }
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
            }
            let rendered = try #require(image.cgImage)
            let text = VNRecognizeTextRequest()
            try VNImageRequestHandler(cgImage: rendered).perform([text])
            let visibleText = (text.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ").lowercased()
            lastFrame = (visibleText, image)
            if matching(visibleText) { return (visibleText, image) }
        } while ContinuousClock.now < deadline
        print("DEVICES IOS TIMEOUT [\(stage)]: \(lastFrame?.text ?? "no frame")")
        if ProcessInfo.processInfo.environment["NETMONITOR_681_RENDER_EVIDENCE"] == "1",
           let png = lastFrame?.image.pngData() {
            Attachment.record(Array(png), named: "681-ios-timeout.png")
        }
        throw FixtureError.missingRenderedState(stage)
    }

    private enum FixtureError: Error { case missingRenderedState(String) }
}
