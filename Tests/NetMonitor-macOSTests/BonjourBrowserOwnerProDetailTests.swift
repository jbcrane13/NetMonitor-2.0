import Testing
import AppKit
import Foundation
import NetMonitorCore
import SwiftData
import SwiftUI
@testable import NetMonitor_macOS

extension BonjourBrowserOwnerTests {
    @Test func openingAndFinishingProDetailLeavesTheScanBrowsing() async throws {
        try await withSetup { setup in
            let coordinator = setup.coordinator
            try #require(coordinator.rescan(.user(setup.otherNetwork)))
            _ = try setup.currentScan()
            try await waitUntil("the scan starts browsing") { setup.phases.at(0)?.isBrowsing == true }
            let scanBrowse = setup.browser.generation
            try #require(setup.browser.isDiscovering)

            let row = detailRow(in: setup)
            // Use the real default browser here to verify the page owns it independently.
            // The browser sends only Bonjour (mDNS) queries and opens no connection to a device.
            let window = showDetail(ProDeviceDetailView(device: row), in: setup)
            defer { window.close() }

            try await waitUntil("the Pro detail's Bonjour lookup completed and saved its labels", timeout: stallTolerance) {
                row.discoveredServices?.filter { $0 == "Alpha" || $0 == "Zulu" } == ["Alpha", "Zulu"]
            }
            #expect(setup.browser.generation == scanBrowse, "opening Pro Detail must not replace the scan's browse")
            #expect(setup.browser.isDiscovering, "finishing Pro Detail must not stop the scan's browse")
        }
    }

    @Test(arguments: [false, true])
    func proDetailStopsItsOwnBrowse(closeEarly: Bool) async throws {
        try await withSetup { setup in
            try #require(setup.coordinator.rescan(.user(setup.otherNetwork)))
            _ = try setup.currentScan()
            try await waitUntil("the scan starts browsing") { setup.phases.at(0)?.isBrowsing == true }
            let scanBrowse = setup.browser.generation
            let row = detailRow(in: setup)
            let detailBrowser = DetailBrowserFixture()
            let window = showDetail(ProDeviceDetailView(device: row, makeBonjourScanner: { detailBrowser }), in: setup)
            defer { window.close() }

            try await waitUntil("the detail starts its own browse", timeout: stallTolerance) { detailBrowser.startedAt != nil }
            let started = try #require(detailBrowser.startedAt)
            try #require(detailBrowser.isDiscovering)
            #expect(setup.browser.isDiscovering)
            #expect(setup.browser.generation == scanBrowse)
            if closeEarly {
                window.contentView = nil
                window.close()
            }

            try await waitUntil("the detail stops its browse", timeout: stallTolerance) { detailBrowser.stoppedAt != nil }
            #expect(!detailBrowser.isDiscovering)
            #expect(detailBrowser.stopCount == 1)
            #expect(setup.browser.isDiscovering)
            #expect(setup.browser.generation == scanBrowse)
            if closeEarly {
                let stopped = try #require(detailBrowser.stoppedAt)
                #expect(stopped - started < .seconds(4), "closing the page stops the browse before its normal four-second window")
            } else {
                #expect(row.discoveredServices == ["Alpha", "Fixture Web (_http._tcp)", "Zulu"])
            }
        }
    }

    @Test func detailDisplaysTheCurrentInterfaceAfterTheOriginalBrowseSaves() async throws {
        try await withSetup { setup in
            let context = setup.coordinator.modelContext
            let original = detailRow(in: setup)
            original.deviceGroupID = UUID()
            original.groupPrimaryID = original.id
            let newer = LocalDevice(ipAddress: "127.0.0.10", macAddress: "", hostname: "other-interface.local")
            newer.deviceGroupID = original.deviceGroupID
            newer.groupPrimaryID = original.id
            newer.lastSeen = original.lastSeen.addingTimeInterval(-60)
            newer.openPorts = [443]
            newer.discoveredServices = ["Other interface label"]
            context.insert(newer)
            try context.save()

            let browser = DetailBrowserFixture()
            let reply = Gate()
            let window = showDetail(ProDeviceDetailView(device: original, makeBonjourScanner: { browser }), in: setup, holding: reply)
            defer {
                reply.open()
                window.close()
            }

            try await waitUntil("the original interface's Bonjour resolve is held") { reply.isWaiting }
            let before = DeviceGroupMembers.projection(of: original, rows: [original, newer])
            #expect(before.current.id == original.id)
            #expect(ProDeviceDetailView.displayedBonjourServices(for: before) == ["Zulu", "Alpha"])

            newer.lastSeen = original.lastSeen.addingTimeInterval(1)
            try context.save()
            reply.open()
            try await waitUntil("the original browse stopped after saving") { browser.stopCount == 1 }

            let reader = ModelContext(setup.container)
            let savedOriginal = try #require(reader.model(for: original.persistentModelID) as? LocalDevice)
            let savedNewer = try #require(reader.model(for: newer.persistentModelID) as? LocalDevice)
            #expect(savedOriginal.discoveredServices == ["Alpha", "Fixture Web (_http._tcp)", "Zulu"])
            let after = DeviceGroupMembers.projection(of: savedOriginal, rows: [savedOriginal, savedNewer])
            #expect(after.primary.id == original.id)
            #expect(after.current.id == newer.id)
            #expect(after.current.openPorts == [443])
            #expect(ProDeviceDetailView.displayedBonjourServices(for: after) == ["Other interface label"])
        }
    }

    @Test(arguments: [true, false])
    func lateBonjourReplyRespectsNewerAddressOwners(otherIsNewer: Bool) async throws {
        try await withSetup { setup in
            let context = setup.coordinator.modelContext
            let original = detailRow(in: setup)
            original.networkProfileID = setup.otherNetwork.id
            original.lastSeen = Date().addingTimeInterval(-60)
            try context.save()

            let reply = Gate()
            let browser = DetailBrowserFixture()
            let window = showDetail(ProDeviceDetailView(device: original, makeBonjourScanner: { browser }), in: setup, holding: reply)
            defer {
                reply.open()
                window.contentView = nil
                window.close()
            }

            try await waitUntil("the original row's Bonjour reply is held") { reply.isWaiting }
            let other = LocalDevice(
                ipAddress: original.ipAddress, macAddress: "02:00:00:00:00:02",
                hostname: "scan-host.local", networkProfileID: original.networkProfileID
            )
            other.lastSeen = original.lastSeen.addingTimeInterval(otherIsNewer ? 1 : -1)
            other.discoveredServices = ["Scan label"]
            context.insert(other)
            try context.save()

            reply.open()
            try await waitUntil("the page's browse stopped after the reply") { browser.stopCount == 1 }

            let reader = ModelContext(setup.container)
            let savedOriginal = try #require(reader.model(for: original.persistentModelID) as? LocalDevice)
            let savedOther = try #require(reader.model(for: other.persistentModelID) as? LocalDevice)
            let expectedLabels = otherIsNewer ? ["Zulu", "Alpha"] : ["Alpha", "Fixture Web (_http._tcp)", "Zulu"]
            #expect(savedOriginal.discoveredServices == expectedLabels)
            #expect(savedOther.discoveredServices == ["Scan label"])
            let displayed = DeviceGroupMembers.projection(of: original, rows: [original])
            #expect(ProDeviceDetailView.displayedBonjourServices(for: displayed) == expectedLabels)
        }
    }

    enum DetailBrowseCase: CaseIterable {
        case recentlySeen, lastSeenSixteenMinutesAgo, heldBrowserStart, closesWhileStarting, listUpdatedDuringBrowse
        case offline, cached, closesWhileOnline, closesWhileOffline, closesWhileCached

        var status: DeviceStatus {
            switch self {
            case .offline, .closesWhileOffline: .offline
            case .cached, .closesWhileCached: .cached
            default: .online
            }
        }

        var closesEarly: Bool { [.closesWhileOnline, .closesWhileOffline, .closesWhileCached, .closesWhileStarting].contains(self) }
    }

    @Test(arguments: DetailBrowseCase.allCases)
    func detailLabelsOnlyTheOpenOnlineRow(scenario: DetailBrowseCase) async throws {
        try await withSetup { setup in
            let row = detailRow(in: setup)
            let minutesAgo = scenario == .lastSeenSixteenMinutesAgo ? 16 : 1
            row.lastSeen = Date().addingTimeInterval(-60 * Double(minutesAgo))
            let other = LocalDevice(ipAddress: "127.0.0.10", macAddress: "", hostname: "fixture.local")
            other.discoveredServices = ["Other saved label"]
            setup.coordinator.modelContext.insert(other)
            let browser = DetailBrowserFixture(services: [
                BonjourService(name: "Fixture Web", type: "_http._tcp"),
                BonjourService(name: "Unrelated", type: "_ssh._tcp", hostName: "fixture.local", addresses: ["127.0.0.10"])
            ], holdStart: [.heldBrowserStart, .closesWhileStarting].contains(scenario))
            let reply = scenario == .listUpdatedDuringBrowse ? Gate() : nil
            let window = showDetail(ProDeviceDetailView(device: row, makeBonjourScanner: { browser }), in: setup, holding: reply)
            defer {
                reply?.open()
                browser.finishStarting()
                window.close()
            }

            try await waitUntil("the detail requests a browse") { browser.startedAt != nil }
            row.status = scenario.status
            if scenario == .heldBrowserStart {
                let requested = try #require(browser.startedAt)
                // Hold past the entire production lookup window, then publish the first replies.
                try await ContinuousClock().sleep(until: requested + .seconds(5))
                #expect(browser.stopCount == 0, "the lookup window must not expire while the browser is starting")
                browser.finishStarting()
            }
            if scenario == .closesWhileStarting {
                try await waitUntil("the page is waiting for browser start") { browser.isWaitingForStart }
            }
            if let reply {
                try await waitUntil("the page is waiting for a Bonjour resolution") { reply.isWaiting }
            }
            let refreshedDuringBrowse = scenario == .closesWhileStarting
                ? ["Zulu refreshed label", "Alpha refreshed label"] : ["Refreshed during browse"]
            if scenario.closesEarly || scenario == .listUpdatedDuringBrowse {
                row.discoveredServices = refreshedDuringBrowse
                try setup.coordinator.modelContext.save()
            }
            if scenario.closesEarly {
                window.contentView = nil
                window.close()
            }
            reply?.open()
            try await waitUntil("the detail stops browsing") { browser.stopCount == 1 }
            #expect(!browser.isDiscovering)

            switch scenario {
            case .closesWhileOnline, .closesWhileOffline, .closesWhileCached:
                #expect(row.discoveredServices == refreshedDuringBrowse)
            case .closesWhileStarting:
                let reader = ModelContext(setup.container)
                let saved = try #require(reader.model(for: row.persistentModelID) as? LocalDevice)
                #expect(saved.discoveredServices == refreshedDuringBrowse)
            case .recentlySeen, .heldBrowserStart:
                #expect(row.discoveredServices == ["Alpha", "Fixture Web (_http._tcp)", "Zulu"])
            case .listUpdatedDuringBrowse:
                let reader = ModelContext(setup.container)
                let saved = try #require(reader.model(for: row.persistentModelID) as? LocalDevice)
                #expect(saved.discoveredServices == ["Fixture Web (_http._tcp)", "Refreshed during browse"])
            case .offline, .cached, .lastSeenSixteenMinutesAgo:
                #expect(row.discoveredServices == ["Zulu", "Alpha"])
            }
            #expect(other.discoveredServices == ["Other saved label"])
            #expect(row.status == scenario.status)
        }
    }

    private func detailRow(in setup: Setup) -> LocalDevice {
        let row = LocalDevice(ipAddress: "127.0.0.1", macAddress: "", hostname: "fixture.local", vendor: "Fixture")
        row.openPorts = [80]
        // The real enrichment sorts these labels before saving, even without any LAN replies.
        row.discoveredServices = ["Zulu", "Alpha"]
        setup.coordinator.modelContext.insert(row)
        return row
    }

    private func showDetail(_ detail: ProDeviceDetailView, in setup: Setup, holding reply: Gate? = nil) -> NSWindow {
        var detail = detail
        detail.measureLatency = { _ in
            ShellPingResult(transmitted: 5, received: 0, packetLoss: 100, minLatency: 0, avgLatency: 0, maxLatency: 0, stddevLatency: 0)
        }
        detail.lookupMaker = { _ in nil }
        detail.lookupHostname = { _ in nil }
        detail.bonjourLookup.ipv4Addresses = { service in
            guard service.name == "Fixture Web" else { return service.addresses }
            await reply?.wait()
            return ["127.0.0.1"]
        }
        HostedPageStores.keep(setup.container)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: detail.environment(setup.coordinator).modelContainer(setup.container))
        window.orderBack(nil)
        return window
    }
}

@MainActor
private final class DetailBrowserFixture: BonjourDiscoveryServiceProtocol {
    let isBrowseUsable = true
    let discoveredServices: [BonjourService]
    private let startGate: BonjourBrowserOwnerTests.Gate?

    init(
        services: [BonjourService] = [
            BonjourService(name: "Fixture Web", type: "_http._tcp", addresses: ["127.0.0.1"]),
            BonjourService(name: "Other service", type: "_ssh._tcp", hostName: "different.local")
        ],
        holdStart: Bool = false
    ) {
        discoveredServices = services
        startGate = holdStart ? BonjourBrowserOwnerTests.Gate() : nil
    }

    private(set) var isDiscovering = false
    private(set) var startedAt: ContinuousClock.Instant?
    private(set) var stoppedAt: ContinuousClock.Instant?
    private(set) var stopCount = 0
    private(set) var isWaitingForStart = false
    private var continuation: AsyncStream<BonjourService>.Continuation?

    func discoveryStream(serviceType: String?) -> AsyncStream<BonjourService> {
        #expect(serviceType == nil, "the detail browses its usual types")
        startedAt = .now
        isDiscovering = true
        let (stream, continuation) = AsyncStream.makeStream(of: BonjourService.self)
        self.continuation = continuation
        if startGate == nil { yieldServices() }
        return stream
    }

    func browsersStarted() async -> Bool {
        guard let startGate else { return isDiscovering }
        isWaitingForStart = true
        await withTaskCancellationHandler {
            await startGate.wait()
        } onCancel: {
            Task { @MainActor in startGate.open() }
        }
        isWaitingForStart = false
        return isDiscovering && !Task.isCancelled
    }

    func finishStarting() {
        guard let startGate else { return }
        startGate.open()
        yieldServices()
    }

    private func yieldServices() {
        for service in discoveredServices {
            continuation?.yield(service)
        }
    }

    func stopDiscovery() {
        stopCount += 1
        stoppedAt = .now
        isDiscovering = false
        continuation?.finish()
        continuation = nil
    }

    func startDiscovery(serviceType: String?) {
        Issue.record("The page should use the discovery stream")
    }

    func resolveService(_ service: BonjourService) async -> BonjourService? { nil }
}
