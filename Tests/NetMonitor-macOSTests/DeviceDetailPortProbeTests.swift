import AppKit
import SwiftData
import SwiftUI
import Testing
import Foundation
import NetMonitorCore
@testable import NetMonitor_macOS

// MARK: - #549: device detail probes the quick scan's ports

@Suite("Device detail port probe (#549)")
struct DeviceDetailPortProbeTests {
    /// A device opened before any scan is probed on exactly the ports a scan probes, so the two can't
    /// drift: telnet (23), a security-rule port the old detail list lacked, is among them and found.
    @Test func detailProbesTheQuickScanPortsAndKeepsTheOpenOnes() async {
        let scanner = RecordingPortScanner(open: [23, 80])

        let found = await ProDeviceDetailView.probeOpenPorts(on: "192.0.2.30", using: scanner)

        #expect(scanner.requested == [QuickPortScanPhase.commonPorts])
        #expect(scanner.requested.first?.contains(23) == true)
        #expect(found == [23, 80])
    }
}

/// Answers every requested port, open when listed; records the ports each scan asked for.
private final class RecordingPortScanner: PortScannerServiceProtocol, @unchecked Sendable {
    private let open: Set<Int>
    private(set) var requested: [[Int]] = []

    init(open: Set<Int>) {
        self.open = open
    }

    func scan(host: String, ports: [Int], timeout: TimeInterval) async -> AsyncStream<PortScanResult> {
        requested.append(ports)
        let open = open
        return AsyncStream { continuation in
            for port in ports {
                continuation.yield(PortScanResult(port: port, state: open.contains(port) ? .open : .closed))
            }
            continuation.finish()
        }
    }

    func stop() async {}
}

@Suite("Pro detail enrichment (#876)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ProDeviceDetailEnrichmentTests {
    @Test func openPageKeepsAllThreeLookupsAliveAndSavesTheirResults() async throws {
        let fixture = try makeFixture()
        let lastSeen = fixture.row.lastSeen
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("latency, maker and hostname requests are in flight") { fixture.lookups.allStarted }
        fixture.lookups.release()
        try await waitUntil("all three fixture requests returned") { fixture.lookups.allReturned }

        #expect(fixture.lookups.cancelled.isEmpty, "lookups must stay alive while the Pro page is open")
        #expect(fixture.row.lastLatency == 2)
        #expect(fixture.row.latencyHistory == [2])
        #expect(fixture.row.vendor == "Fixture Maker")
        #expect(fixture.row.hostname == "fixture-host.local")
        #expect(fixture.row.status == .online)
        #expect(fixture.row.lastSeen == lastSeen)
    }

    @Test(arguments: [DeviceStatus.offline, .cached], [false, true])
    func anAnsweringAddressDoesNotUpdateAnAbsentRow(status: DeviceStatus, changesWhileOpen: Bool) async throws {
        let fixture = try makeFixture(status: changesWhileOpen ? .online : status, lastLatency: 42)
        let lastSeen = fixture.row.lastSeen
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("the lookups are in flight for the saved address") { fixture.lookups.allStarted }
        if changesWhileOpen {
            fixture.row.status = status
        }
        fixture.lookups.release()
        try await waitUntil("the saved address returned latency and a hostname") { fixture.lookups.allReturned }

        #expect(fixture.row.status == status)
        #expect(fixture.row.lastSeen == lastSeen)
        #expect(fixture.row.lastLatency == 42)
        #expect(fixture.row.latencyHistory.isEmpty)
        #expect(fixture.row.hostname == nil)
        #expect(fixture.row.vendor == "Fixture Maker")
    }

    @Test func closingThePageCancelsLookupsAndDropsTheirLateResults() async throws {
        let fixture = try makeFixture()
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("all three requests are in flight before closing") { fixture.lookups.allStarted }
        try #require(fixture.lookups.cancelled.isEmpty, "the page is still open")
        fixture.close()
        try await waitUntil("closure cancels all three requests while they are held") { fixture.lookups.allCancelled }
        fixture.lookups.release()
        try await waitUntil("the cancelled services still return their late values") { fixture.lookups.allReturned }

        #expect(fixture.row.lastLatency == nil)
        #expect(fixture.row.vendor == nil)
        #expect(fixture.row.hostname == nil)
    }

    @Test func aPathChangeStillRejectsAllThreeLateResults() async throws {
        let fixture = try makeFixture()
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("all three requests started on the old path") { fixture.lookups.allStarted }
        fixture.joinClock.noteResume()
        fixture.lookups.release()
        try await waitUntil("all three requests returned after the path change") { fixture.lookups.allReturned }

        #expect(fixture.lookups.cancelled.isEmpty)
        #expect(fixture.row.lastLatency == nil)
        #expect(fixture.row.vendor == nil)
        #expect(fixture.row.hostname == nil)
    }

    private struct Fixture {
        let container: ModelContainer
        let window: NSWindow
        let row: LocalDevice
        let lookups: HeldDetailLookups
        let joinClock: NetworkJoinClock

        @MainActor
        func close() {
            window.contentView = nil
            window.close()
        }
    }

    private func makeFixture(status: DeviceStatus = .online, lastLatency: Double? = nil) throws -> Fixture {
        let stores = DeviceDiscoveryCoordinatorReconcileTests()
        let (container, context) = try stores.makeStore()
        let joinClock = NetworkJoinClock.forTests
        let coordinator = stores.makeCoordinator(context, clock: TestClock(.now), joinClock: joinClock)
        let row = LocalDevice(ipAddress: "192.0.2.30", macAddress: "02:00:00:00:00:01", status: status, lastLatency: lastLatency)
        row.lastSeen = Date(timeIntervalSince1970: 1_700_000_000)
        row.openPorts = [80]
        context.insert(row)
        try context.save()

        let lookups = HeldDetailLookups()
        var detail = ProDeviceDetailView(device: row, makeBonjourScanner: { EmptyDetailBrowser() })
        detail.measureLatency = lookups.measureLatency
        detail.lookupMaker = lookups.lookupMaker
        detail.lookupHostname = lookups.lookupHostname
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: detail.environment(coordinator).modelContainer(container))
        window.orderBack(nil)
        return Fixture(container: container, window: window, row: row, lookups: lookups, joinClock: joinClock)
    }

    private func waitUntil(
        _ description: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), description, sourceLocation: sourceLocation)
    }
}

/// No lookup leaves the test. Each fake reports cancellation and can still return a late value.
@MainActor
private final class HeldDetailLookups {
    enum Probe: CaseIterable, Sendable {
        case latency, maker, hostname
    }

    private var started: Set<Probe> = []
    private var returned: Set<Probe> = []
    private(set) var cancelled: Set<Probe> = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    var allStarted: Bool { started.count == Probe.allCases.count }
    var allReturned: Bool { returned.count == Probe.allCases.count }
    var allCancelled: Bool { cancelled.count == Probe.allCases.count }

    func measureLatency(_ host: String) async throws -> ShellPingResult {
        #expect(host == "192.0.2.30")
        await hold(.latency)
        returned.insert(.latency)
        return ShellPingResult(transmitted: 5, received: 5, packetLoss: 0, minLatency: 1, avgLatency: 2, maxLatency: 3, stddevLatency: 0.5)
    }

    func lookupMaker(_ mac: String) async -> String? {
        #expect(mac == "02:00:00:00:00:01")
        await hold(.maker)
        returned.insert(.maker)
        return "Fixture Maker"
    }

    func lookupHostname(_ host: String) async -> String? {
        #expect(host == "192.0.2.30")
        await hold(.hostname)
        returned.insert(.hostname)
        return "fixture-host.local"
    }

    private func hold(_ probe: Probe) async {
        started.insert(probe)
        await withTaskCancellationHandler {
            if !isReleased {
                await withCheckedContinuation { waiters.append($0) }
            }
        } onCancel: {
            Task { @MainActor in _ = self.cancelled.insert(probe) }
        }
        if Task.isCancelled {
            cancelled.insert(probe)
        }
    }

    func release() {
        isReleased = true
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
    }
}

@MainActor
private final class EmptyDetailBrowser: BonjourDiscoveryServiceProtocol {
    let discoveredServices: [BonjourService] = []
    let isDiscovering = false

    func discoveryStream(serviceType: String?) -> AsyncStream<BonjourService> {
        AsyncStream { $0.finish() }
    }

    func startDiscovery(serviceType: String?) {}
    func stopDiscovery() {}
    func resolveService(_ service: BonjourService) async -> BonjourService? { nil }
}
