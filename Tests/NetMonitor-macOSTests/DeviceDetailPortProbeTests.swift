import Testing
import AppKit
import SwiftData
import SwiftUI
import Foundation
import NetMonitorCore
import NetworkScanKit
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
    @Test(arguments: [nil as String?, ""])
    func openPageShowsTheHostnameWithoutSavingIt(initialHostname: String?) async throws {
        let fixture = try makeFixture(hostname: initialHostname)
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
        #expect(try fixture.savedRow().hostname == initialHostname)
        try await waitUntil("the hostname lookup appears in the hosted detail") { fixture.containsAccessibleText("fixture-host.local") }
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

    @Test func aScanCanMoveTheRowWithoutAcceptingOldAddressReadings() async throws {
        let fixture = try makeFixture(lastLatency: 42)
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("the old address is being pinged and resolved") { fixture.lookups.allStarted }
        let moved = DeviceDiscoveryCoordinatorReconcileTests.device("192.0.2.31", nil, mac: fixture.row.macAddress)
        try #require(fixture.coordinator.reconcileScan([moved], profileID: nil))
        let reloaded = try fixture.savedRow()
        try #require(reloaded.ipAddress == "192.0.2.31")
        try #require(reloaded.status == .online)
        try #require(reloaded.hostname == nil)

        fixture.lookups.release()
        try await waitUntil("the old-address lookups returned") { fixture.lookups.allReturned }

        let row = try fixture.savedRow()
        #expect(row.ipAddress == "192.0.2.31")
        #expect(row.lastLatency == 42)
        #expect(row.hostname == nil)
        #expect(row.vendor == nil)
        #expect(fixture.lookups.cancelled.isEmpty)
        #expect(fixture.row.latencyHistory.isEmpty)
        try await waitUntil("the hosted detail shows the moved interface") { fixture.containsAccessibleText("192.0.2.31") }
        #expect(!fixture.containsAccessibleText("fixture-host.local"))
    }

    @Test func aScanFillingEmptyFieldsWinsOverTheInFlightLookups() async throws {
        let fixture = try makeFixture()
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("the missing maker and hostname are being looked up") { fixture.lookups.allStarted }
        let observation = DiscoveredDevice(
            ipAddress: fixture.row.ipAddress, hostname: "scan-host.local", vendor: "Scan Maker",
            macAddress: fixture.row.macAddress, latency: nil, discoveredAt: .now, source: .local
        )
        try #require(fixture.coordinator.reconcileScan([observation], profileID: nil))
        let reloaded = try fixture.savedRow()
        try #require(reloaded.hostname == "scan-host.local")
        try #require(reloaded.vendor == "Scan Maker")

        fixture.lookups.release()
        try await waitUntil("the late maker and hostname returned") { fixture.lookups.allReturned }

        let row = try fixture.savedRow()
        #expect(row.hostname == "scan-host.local")
        #expect(row.vendor == "Scan Maker")
    }

    @Test(arguments: [false, true])
    func changingOnlyTheMACRejectsAllReadings(startedWithoutMAC: Bool) async throws {
        let fixture = try makeFixture(lastLatency: 42, macAddress: startedWithoutMAC ? "" : "02:00:00:00:00:01")
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("lookups for the original MAC state are in flight") {
            startedWithoutMAC ? fixture.lookups.addressLookupsStarted : fixture.lookups.allStarted
        }
        fixture.row.macAddress = "02:00:00:00:00:02"
        try fixture.container.mainContext.save()
        fixture.lookups.release()
        try await waitUntil("the lookups for the original row returned") {
            startedWithoutMAC ? fixture.lookups.addressLookupsReturned : fixture.lookups.allReturned
        }

        let row = try fixture.savedRow()
        #expect(row.macAddress == "02:00:00:00:00:02")
        #expect(row.lastLatency == 42)
        #expect(row.hostname == nil)
        #expect(row.vendor == nil)
        #expect(fixture.lookups.cancelled.isEmpty)
        #expect(fixture.row.latencyHistory.isEmpty)
    }

    @Test func adoptingALegacyRowRejectsReadingsStartedBeforeTheAdoption() async throws {
        let fixture = try makeFixture(lastLatency: 42)
        let profileID = UUID()
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("lookups on the unassigned row are in flight") { fixture.lookups.allStarted }
        let observation = DeviceDiscoveryCoordinatorReconcileTests.device(fixture.row.ipAddress, nil, mac: fixture.row.macAddress)
        try #require(fixture.coordinator.reconcileScan([observation], profileID: profileID))
        let reloaded = try fixture.savedRow()
        try #require(reloaded.networkProfileID == profileID)
        try #require(reloaded.status == .online)

        fixture.lookups.release()
        try await waitUntil("the lookups from before adoption returned") { fixture.lookups.allReturned }

        let row = try fixture.savedRow()
        #expect(row.networkProfileID == profileID)
        #expect(row.lastLatency == 42)
        #expect(row.hostname == nil)
        #expect(row.vendor == nil)
        #expect(fixture.lookups.cancelled.isEmpty)
        #expect(fixture.row.latencyHistory.isEmpty)
    }

    private struct Fixture {
        let container: ModelContainer
        let window: NSWindow
        let row: LocalDevice
        let lookups: HeldDetailLookups
        let joinClock: NetworkJoinClock
        let coordinator: DeviceDiscoveryCoordinator

        @MainActor
        func savedRow() throws -> LocalDevice {
            let id = row.id
            let descriptor = FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == id })
            return try #require(try ModelContext(container).fetch(descriptor).first)
        }

        @MainActor
        func containsAccessibleText(_ text: String) -> Bool {
            guard let root = window.contentView else { return false }
            root.layoutSubtreeIfNeeded()
            var pending: [AnyObject] = [window, root]
            var visited = Set<ObjectIdentifier>()
            while let node = pending.popLast() {
                guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
                if let view = node as? NSView { pending.append(contentsOf: view.subviews) }
                guard let element = node as? any NSAccessibilityProtocol else { continue }
                let value = element.accessibilityValue()
                let parts = [value as? String, (value as? NSAttributedString)?.string, element.accessibilityLabel(), element.accessibilityTitle()]
                if parts.contains(where: { $0?.contains(text) == true }) { return true }
                pending.append(contentsOf: (element.accessibilityChildren() ?? []).map { $0 as AnyObject })
                if element.isAccessibilityElement() == false {
                    pending.append(contentsOf: NSAccessibility.unignoredChildrenForOnlyChild(from: node).map { $0 as AnyObject })
                }
            }
            return false
        }

        @MainActor
        func close() {
            window.contentView = nil
            window.close()
        }
    }

    private func makeFixture(
        status: DeviceStatus = .online, lastLatency: Double? = nil, macAddress: String = "02:00:00:00:00:01", hostname: String? = nil
    ) throws -> Fixture {
        let stores = DeviceDiscoveryCoordinatorReconcileTests()
        let (container, context) = try stores.makeStore()
        let joinClock = NetworkJoinClock.forTests
        let coordinator = stores.makeCoordinator(context, clock: TestClock(.now), joinClock: joinClock)
        let row = LocalDevice(ipAddress: "192.0.2.30", macAddress: macAddress, hostname: hostname, status: status, lastLatency: lastLatency)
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
        return Fixture(container: container, window: window, row: row, lookups: lookups, joinClock: joinClock, coordinator: coordinator)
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

    var addressLookupsStarted: Bool { started.contains(.latency) && started.contains(.hostname) }
    var addressLookupsReturned: Bool { returned.contains(.latency) && returned.contains(.hostname) }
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
