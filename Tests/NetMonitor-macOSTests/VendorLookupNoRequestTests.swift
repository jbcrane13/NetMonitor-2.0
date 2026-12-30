import Foundation
import NetMonitorCore
import NetworkScanKit
import os
import SwiftData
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

    /// A maker saved earlier, perhaps by the old online lookup, stays. The scan is saved directly:
    /// this version's coordinator would browse the local network if it ran the scan itself.
    @Test func aRescanKeepsASavedMakerThatIsNotInTheList() async throws {
        MacVendorsTrap.start()
        defer { MacVendorsTrap.stop() }
        let container = try makeStore()
        let context = container.mainContext
        let device = LocalDevice(ipAddress: "192.0.2.24", macAddress: unlisted, vendor: "Saved Maker")
        let scanned = Date().addingTimeInterval(-3600)
        device.lastSeen = scanned
        context.insert(device)
        try context.save()
        #expect(device.manufacturer == nil)
        let accumulator = ScanAccumulator()
        await accumulator.upsert(DiscoveredDevice(
            ipAddress: "192.0.2.24", hostname: nil, vendor: nil, macAddress: unlisted, latency: nil, discoveredAt: Date(), source: .local
        ))
        await VendorLookupPhase(service: MACVendorLookupService()).execute(
            context: ScanContext(hosts: [], subnetFilter: { _ in true }, localIP: nil), accumulator: accumulator, onProgress: { _ in }
        )

        #expect(await makeCoordinator(context).reconcileScan(accumulator.snapshot(), profileID: nil))

        #expect(MacVendorsTrap.requests.isEmpty)
        let rows = try context.fetch(FetchDescriptor<LocalDevice>())
        #expect(rows.map(\.id) == [device.id])
        let row = try #require(rows.first)
        #expect(row.lastSeen > scanned, "the scan found this device again")
        #expect(row.vendor == "Saved Maker")
        #expect(row.manufacturer == nil)
    }

    private func makeCoordinator(_ context: ModelContext) -> DeviceDiscoveryCoordinator {
        DeviceDiscoveryCoordinator(
            modelContext: context,
            bonjourScanner: BonjourDiscoveryService(),
            networkProfileManager: NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [] }),
            scanHistory: .forTesting(), dispatcher: DeviceEventDispatcher(), joinClock: .forTests, gatewayIP: { nil }
        )
    }

    private func makeStore() throws -> ModelContainer {
        let url = FileManager.default.temporaryDirectory.appending(path: "VendorLookup-\(UUID().uuidString).store")
        return try MacPersistence.makeOutcome(storeURL: url, inMemory: true).store
    }
}

/// Answers every request to macvendors.com that reaches the shared session, and records it.
private final class MacVendorsTrap: URLProtocol {
    private static let seen = OSAllocatedUnfairLock(initialState: [String]())

    static var requests: [String] { seen.withLock { $0 } }

    static func start() {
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
        client?.urlProtocol(self, didLoad: Data("Online Maker".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
