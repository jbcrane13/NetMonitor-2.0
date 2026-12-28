import AppKit
import NetMonitorCore
import NetworkScanKit
import SwiftData
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// The Pro device page of a grouped device whose current interface isn't the primary (#888).
@Suite("Pro page shows the current interface (#888)", .serialized)
@MainActor
struct ProDeviceCurrentInterfaceTests {
    @Test func theRowsAreTheCurrentInterfaces() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }

        try await fixture.waitUntilShown()

        #expect(fixture.value(beside: "Hostname") == "current-host")
        #expect(fixture.value(beside: "Resolved") == "current-resolved.local")
        #expect(fixture.value(beside: "Network Chip") == "Current Chip")
        #expect(fixture.value(beside: "OUI") == "286FB9")
        #expect(fixture.value(beside: "Manufacturer") == "Device Maker")
        try fixture.save("888-rows")
    }

    @Test func aRowTheCurrentInterfaceHasNothingForIsNotShown() async throws {
        let fixture = try Fixture { current in
            current.hostname = nil
            current.vendor = "Device Maker"
        }
        defer { fixture.close() }

        try await fixture.waitUntilShown()

        #expect(!fixture.shows("Hostname"))
        #expect(!fixture.shows("Network Chip"), "the chip's maker is the Manufacturer shown")
    }

    @Test func theLatencyStatsAreBlankOnceAnotherInterfaceIsCurrent() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        try await HostedWindow.waitUntil("the current interface's samples are shown") { fixture.value(under: "AVG") == "20 ms" }
        #expect(fixture.value(under: "MIN") == "10 ms")
        #expect(fixture.value(under: "MAX") == "30 ms")

        // The primary answers last, so it is the current interface now.
        fixture.primary.lastSeen = Date().addingTimeInterval(1)
        try fixture.container.mainContext.save()
        try await HostedWindow.waitUntil("the page shows the other interface") { fixture.value(beside: "IP Address") == "192.0.2.40" }

        #expect(fixture.value(under: "CUR") == "77 ms")
        #expect(fixture.value(under: "MIN") == "—")
        #expect(fixture.value(under: "MAX") == "—")
        #expect(fixture.value(under: "AVG") == "—")
        try fixture.save("888-latency")
    }

    /// The samples belong to the interface the ping went to, not to the one current when it returns.
    @Test func aPingThatReturnsAfterAnotherInterfaceTookOverIsNotShownForIt() async throws {
        let ping = HeldPing()
        let fixture = try Fixture(beforeThePingReturns: { await ping.hold() })
        defer {
            ping.release()
            fixture.close()
        }
        let pinged = try #require(fixture.current)
        try await HostedWindow.waitUntil("the current interface's ping is under way") { ping.isHeld }

        fixture.primary.lastSeen = Date().addingTimeInterval(1)
        try fixture.container.mainContext.save()
        try await HostedWindow.waitUntil("the page shows the other interface") { fixture.value(beside: "IP Address") == "192.0.2.40" }
        ping.release()
        try await HostedWindow.waitUntil("the pinged interface's row has the result") { pinged.lastLatency == 20 }

        #expect(fixture.value(under: "MIN") == "—")
        #expect(fixture.value(under: "MAX") == "—")
        #expect(fixture.value(under: "AVG") == "—")

        // Back to the pinged interface: its samples are there to show.
        pinged.lastSeen = Date().addingTimeInterval(2)
        try fixture.container.mainContext.save()
        try await HostedWindow.waitUntil("the page shows the pinged interface") { fixture.value(beside: "IP Address") == "192.0.2.41" }
        #expect(fixture.value(under: "MIN") == "10 ms")
        #expect(fixture.value(under: "MAX") == "30 ms")
        #expect(fixture.value(under: "AVG") == "20 ms")
    }

    /// Only the other interface has a reading until the current one's ping returns (#1010).
    @Test func theLatencyIsTheCurrentInterfacesOrADash() async throws {
        let ping = HeldPing()
        let fixture = try Fixture(beforeThePingReturns: { await ping.hold() })
        defer {
            ping.release()
            fixture.close()
        }
        try await HostedWindow.waitUntil("the current interface's ping is under way") { ping.isHeld }
        try await HostedWindow.waitUntil("the page shows the latency stats") {
            fixture.value(beside: "IP Address") == "192.0.2.41" && fixture.shows("CUR")
        }

        #expect(fixture.value(under: "CUR") == "—")
        #expect(!fixture.shows("77 ms"), "the other interface's reading is nowhere on the page")
        try fixture.save("1010-no-reading")

        ping.release()
        try await HostedWindow.waitUntil("the current interface's reading is shown") { fixture.value(under: "CUR") == "20 ms" }
    }

    @Test func aSingleInterfaceShowsItsOwn() async throws {
        let fixture = try Fixture(grouped: false)
        defer { fixture.close() }

        try await HostedWindow.waitUntil("the samples are shown") { fixture.value(under: "AVG") == "20 ms" }

        #expect(fixture.value(beside: "Hostname") == "primary-host")
        #expect(fixture.value(beside: "Resolved") == "primary-resolved.local")
        #expect(fixture.value(beside: "Network Chip") == "Primary Chip")
        #expect(fixture.value(beside: "OUI") == "103456")
    }
}

/// A primary interface and a newer, current one, on the Pro page of the primary.
@MainActor
private final class Fixture {
    let container: ModelContainer
    let primary: LocalDevice
    /// The grouped device's other interface, current as the page opens.
    private(set) var current: LocalDevice?
    private let page = HostedWindow()
    private let shownIP: String

    init(
        grouped: Bool = true, adjust: (LocalDevice) -> Void = { _ in },
        beforeThePingReturns: @escaping @MainActor () async -> Void = {}
    ) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "ProCurrent-\(UUID().uuidString).store")
        container = try MacPersistence.makeOutcome(storeURL: url, inMemory: true).store
        HostedPageStores.keep(container)
        primary = LocalDevice(ipAddress: "192.0.2.40", macAddress: "10:34:56:78:90:AB", vendor: "Primary Chip")
        primary.manufacturer = "Device Maker"
        // Named by the device itself, so it outranks the MAC prefix's chip maker (ADR-022).
        primary.makerSource = IdentitySource.upnp.rawValue
        primary.hostname = "primary-host"
        primary.resolvedHostname = "primary-resolved.local"
        primary.lastLatency = 77
        primary.lastSeen = Date().addingTimeInterval(-60)
        container.mainContext.insert(primary)
        if grouped {
            let current = LocalDevice(ipAddress: "192.0.2.41", macAddress: "28:6F:B9:11:22:33", vendor: "Current Chip")
            current.hostname = "current-host"
            current.resolvedHostname = "current-resolved.local"
            adjust(current)
            let group = UUID()
            for member in [primary, current] {
                member.deviceGroupID = group
                member.groupPrimaryID = primary.id
            }
            container.mainContext.insert(current)
            self.current = current
        }
        shownIP = grouped ? "192.0.2.41" : "192.0.2.40"
        try container.mainContext.save()

        HostedWindow.readTextAsAccessibility(true)
        var view = ProDeviceDetailView(device: primary, makeBonjourScanner: { QuietBrowser() })
        view.measureLatency = { _ in
            await beforeThePingReturns()
            return ShellPingResult(transmitted: 3, received: 3, packetLoss: 0, minLatency: 10, avgLatency: 20, maxLatency: 30, stddevLatency: 1)
        }
        view.lookupHostname = { _ in nil }
        view.lookupMaker = { _ in nil }
        view.scanPorts = { _ in [] }
        let coordinator = DeviceDiscoveryCoordinator(
            modelContext: container.mainContext,
            bonjourScanner: BonjourDiscoveryService(),
            networkProfileManager: NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [] }),
            localInterfaces: { [("en1", "192.0.2.10")] },
            pipelineFactory: { _ in ScanPipeline(steps: []) },
            portChecker: { _, _, _ in false },
            scanHistory: .forTesting(), dispatcher: DeviceEventDispatcher(), joinClock: .forTests, gatewayIP: { nil }
        )
        // Online, which is when the latency stats show: just scanned. The rows name no network, so
        // the page's live ping may write them.
        let presence = PresenceSnapshot(lastScans: [nil: Date().addingTimeInterval(-120)], now: Date())
        page.show(view.environment(coordinator).environment(\.presence, presence).modelContainer(container))
    }

    func close() {
        page.close()
        HostedWindow.readTextAsAccessibility(false)
    }

    func waitUntilShown() async throws {
        try await HostedWindow.waitUntil("the page shows its interface") { [self] in
            value(beside: "IP Address") == shownIP && value(under: "AVG") == "20 ms"
        }
    }

    func shows(_ label: String) -> Bool {
        texts.contains { $0.text == label }
    }

    /// The value on the same line as `label`, to its right.
    func value(beside label: String) -> String? {
        let all = texts
        guard let frame = all.first(where: { $0.text == label })?.frame else { return nil }
        return all.filter { abs($0.frame.midY - frame.midY) < 4 && $0.frame.minX >= frame.maxX }
            .min { $0.frame.minX < $1.frame.minX }?.text
    }

    /// The value just under `title`, as the latency stats are laid out.
    func value(under title: String) -> String? {
        let all = texts
        guard let frame = all.first(where: { $0.text == title })?.frame else { return nil }
        return all.filter { abs($0.frame.midX - frame.midX) < 6 && $0.frame.maxY <= frame.minY + 2 }
            .max { $0.frame.maxY < $1.frame.maxY }?.text
    }

    /// The page's own window as a PNG in the test's temporary directory, to look at.
    func save(_ name: String) throws {
        let view = try #require(page.window.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(name).png")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: url)
        print("PICTURE \(url.path())")
    }

    private var texts: [(text: String, frame: NSRect)] {
        var queue: [Any] = [page.window]
        var visited = Set<ObjectIdentifier>()
        var found: [(text: String, frame: NSRect)] = []
        while let next = queue.popLast() {
            guard let object = next as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { continue }
            if object.responds(to: NSSelectorFromString("accessibilityValue")),
               let text = object.value(forKey: "accessibilityValue") as? String,
               let frame = object.value(forKey: "accessibilityFrame") as? NSValue {
                found.append((text, frame.rectValue))
            }
            if object.responds(to: NSSelectorFromString("accessibilityChildren")) {
                queue += object.value(forKey: "accessibilityChildren") as? [Any] ?? []
            }
            queue += (object as? NSView)?.subviews ?? []
        }
        return found
    }
}

/// Holds the page's ping until the test lets it return.
@MainActor
private final class HeldPing {
    private var waiter: CheckedContinuation<Void, Never>?
    private var isOpen = false
    var isHeld: Bool { waiter != nil }

    func hold() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}

@MainActor
private final class QuietBrowser: BonjourDiscoveryServiceProtocol {
    let isBrowseUsable = true
    let discoveredServices: [BonjourService] = []
    private(set) var isDiscovering = false
    func discoveryStream(serviceType: String?) -> AsyncStream<BonjourService> { AsyncStream { $0.finish() } }
    func browsersStarted() async -> Bool { false }
    func stopDiscovery() {}
    func startDiscovery(serviceType: String?) {}
    func resolveService(_ service: BonjourService) async -> BonjourService? { nil }
}
