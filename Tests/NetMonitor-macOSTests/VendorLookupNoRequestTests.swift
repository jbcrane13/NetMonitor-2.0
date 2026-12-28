import AppKit
import NetMonitorCore
import NetworkScanKit
import os
import SwiftData
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// A device's maker comes from the bundled list alone: nothing asks macvendors.com (#992).
@Suite("Maker lookups stay on the Mac (#992)", .serialized)
@MainActor
struct VendorLookupNoRequestTests {
    /// A maker-assigned address (not a private one) that the bundled list doesn't have.
    private let unlisted = "10:34:56:78:90:AB"
    private let listed = "28:6F:B9:11:22:33"
    private let listedMaker = "Nokia Shanghai Bell Co., Ltd."

    @Test func theScanPhaseAsksNoOne() async throws {
        MacVendorsTrap.start()
        defer { MacVendorsTrap.stop() }
        let accumulator = ScanAccumulator()
        for (ip, mac) in [("192.0.2.20", unlisted), ("192.0.2.21", listed)] {
            await accumulator.upsert(DiscoveredDevice(
                ipAddress: ip, hostname: nil, vendor: nil, macAddress: mac, latency: nil, discoveredAt: Date(), source: .local
            ))
        }

        await VendorLookupPhase(service: MACVendorLookupService()).execute(
            context: ScanContext(hosts: [], subnetFilter: { _ in true }, localIP: nil), accumulator: accumulator, onProgress: { _ in }
        )

        let makers = await Dictionary(uniqueKeysWithValues: accumulator.snapshot().map { ($0.ipAddress, $0.vendor) })
        #expect(makers["192.0.2.20"] == .some(nil))
        #expect(makers["192.0.2.21"] == .some(listedMaker))
        #expect(MacVendorsTrap.requests.isEmpty)
    }

    /// The Pro device page, with its own maker lookup.
    @Test func theProDevicePageAsksNoOne() async throws {
        MacVendorsTrap.start()
        defer { MacVendorsTrap.stop() }
        let container = try makeStore()
        let unknown = LocalDevice(ipAddress: "192.0.2.22", macAddress: unlisted)
        let known = LocalDevice(ipAddress: "192.0.2.23", macAddress: listed)
        container.mainContext.insert(unknown)
        container.mainContext.insert(known)
        try container.mainContext.save()

        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let answered = AnsweredLookups()
        let pages = [detail(of: unknown, in: container, noting: answered), detail(of: known, in: container, noting: answered)]
        defer { pages.forEach { $0.close() } }

        // Each page saves in the same main-actor turn as its lookup returns.
        try await HostedWindow.waitUntil("both lookups have answered") { answered.macs.count == 2 }
        #expect(known.vendor == listedMaker)
        #expect(unknown.vendor == nil)
        // The pages draw what is saved a moment later. Wait for that, then say what it must be.
        for (page, device, expected, picture) in [
            (pages[0], unknown, "Unknown", "992-unlisted"), (pages[1], known, listedMaker, "992-listed")
        ] {
            try await HostedWindow.waitUntil("the Hardware section shows the saved maker") {
                shownMaker(on: page) == device.vendor ?? "Unknown"
            }
            #expect(shownMaker(on: page) == expected)
            try save(page, as: picture)
        }
        #expect(MacVendorsTrap.requests.isEmpty)
    }

    /// A maker saved earlier, perhaps by the old online lookup, stays.
    @Test func aRescanKeepsASavedMakerThatIsNotInTheList() async throws {
        // macvendors.com has no name for it. With a name, the old lookup replaced the saved one.
        MacVendorsTrap.start(answering: "Not Found")
        defer { MacVendorsTrap.stop() }
        let container = try makeStore()
        let context = container.mainContext
        let device = LocalDevice(ipAddress: "192.0.2.24", macAddress: unlisted, vendor: "Saved Maker")
        let scanned = Date().addingTimeInterval(-3600)
        device.lastSeen = scanned
        context.insert(device)
        try context.save()
        #expect(device.manufacturer == nil)
        let seen = FixtureUpsertBox(devices: [DiscoveredDevice(
            ipAddress: "192.0.2.24", hostname: nil, vendor: nil, macAddress: unlisted, latency: nil, discoveredAt: Date(), source: .local
        )])
        let coordinator = makeCoordinator(context, steps: [
            .init(phases: [FixtureUpsertScanPhase(box: seen)], concurrent: false),
            .init(phases: [VendorLookupPhase(service: MACVendorLookupService())], concurrent: false)
        ])

        try #require(coordinator.startScan(countsTowardReviewPrompt: false))
        try await HostedWindow.waitUntil("the scan is done") { !coordinator.isScanning }

        let rows = try context.fetch(FetchDescriptor<LocalDevice>())
        #expect(rows.map(\.id) == [device.id])
        let row = try #require(rows.first)
        #expect(row.lastSeen > scanned, "the scan found this device again")
        #expect(row.vendor == "Saved Maker")
        #expect(row.manufacturer == nil)
    }

    /// The value beside "Manufacturer" in the Hardware section, as an assistive client reads it.
    private func shownMaker(on page: HostedWindow) -> String? {
        var queue: [Any] = [page.window]
        var visited = Set<ObjectIdentifier>()
        var texts: [(text: String, frame: NSRect)] = []
        while let next = queue.popLast() {
            guard let object = next as? NSObject, visited.insert(ObjectIdentifier(object)).inserted else { continue }
            if object.responds(to: NSSelectorFromString("accessibilityValue")),
               let text = object.value(forKey: "accessibilityValue") as? String,
               let frame = object.value(forKey: "accessibilityFrame") as? NSValue {
                texts.append((text, frame.rectValue))
            }
            if object.responds(to: NSSelectorFromString("accessibilityChildren")) {
                queue += object.value(forKey: "accessibilityChildren") as? [Any] ?? []
            }
            queue += (object as? NSView)?.subviews ?? []
        }
        guard let label = texts.first(where: { $0.text == "Manufacturer" })?.frame else { return nil }
        return texts.filter { abs($0.frame.midY - label.midY) < 4 && $0.frame.minX >= label.maxX }
            .min { $0.frame.minX < $1.frame.minX }?.text
    }

    /// The page's own window as a PNG in the test's temporary directory, to look at.
    private func save(_ page: HostedWindow, as name: String) throws {
        let view = try #require(page.window.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(name).png")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: url)
        print("PICTURE \(url.path())")
    }

    private func makeCoordinator(_ context: ModelContext, steps: [ScanPipeline.Step] = []) -> DeviceDiscoveryCoordinator {
        DeviceDiscoveryCoordinator(
            modelContext: context,
            bonjourScanner: BonjourDiscoveryService(),
            networkProfileManager: NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [] }),
            localInterfaces: { [("en1", "192.0.2.10")] },
            pipelineFactory: { _ in ScanPipeline(steps: steps) },
            portChecker: { _, _, _ in false },
            scanHistory: .forTesting(), dispatcher: DeviceEventDispatcher(), joinClock: .forTests, gatewayIP: { nil }
        )
    }

    private func makeStore() throws -> ModelContainer {
        let url = FileManager.default.temporaryDirectory.appending(path: "VendorLookup-\(UUID().uuidString).store")
        let container = try MacPersistence.makeOutcome(storeURL: url, inMemory: true).store
        HostedPageStores.keep(container)
        return container
    }

    /// The page with everything but its maker lookup answered by the test. That lookup stays
    /// the page's own; the test only notes when it has answered.
    private func detail(of device: LocalDevice, in container: ModelContainer, noting answered: AnsweredLookups) -> HostedWindow {
        var view = ProDeviceDetailView(device: device, makeBonjourScanner: { SilentBrowser() })
        view.measureLatency = { _ in
            ShellPingResult(transmitted: 5, received: 0, packetLoss: 100, minLatency: 0, avgLatency: 0, maxLatency: 0, stddevLatency: 0)
        }
        view.lookupHostname = { _ in nil }
        view.scanPorts = { _ in [] }
        let pageLookup = view.lookupMaker
        view.lookupMaker = { mac in
            let maker = await pageLookup(mac)
            answered.macs.insert(mac)
            return maker
        }
        let page = HostedWindow()
        page.show(view.environment(makeCoordinator(container.mainContext)).modelContainer(container))
        return page
    }
}

@MainActor
private final class AnsweredLookups {
    var macs: Set<String> = []
}

/// Answers every request to macvendors.com that reaches the shared session, and records it.
private final class MacVendorsTrap: URLProtocol {
    private static let seen = OSAllocatedUnfairLock(initialState: [String]())

    static var requests: [String] { seen.withLock { $0 } }

    private static let answer = OSAllocatedUnfairLock(initialState: "")

    static func start(answering maker: String = "Online Maker") {
        answer.withLock { $0 = maker }
        seen.withLock { $0 = [] }
        URLProtocol.registerClass(Self.self)
    }

    static func stop() {
        URLProtocol.unregisterClass(Self.self)
    }

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host() == "api.macvendors.com"
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { return }
        Self.seen.withLock { $0.append(url.path()) }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.answer.withLock { $0 }.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
private final class SilentBrowser: BonjourDiscoveryServiceProtocol {
    let isBrowseUsable = true
    let discoveredServices: [BonjourService] = []
    private(set) var isDiscovering = false
    func discoveryStream(serviceType: String?) -> AsyncStream<BonjourService> { AsyncStream { $0.finish() } }
    func browsersStarted() async -> Bool { false }
    func stopDiscovery() {}
    func startDiscovery(serviceType: String?) {}
    func resolveService(_ service: BonjourService) async -> BonjourService? { nil }
}
