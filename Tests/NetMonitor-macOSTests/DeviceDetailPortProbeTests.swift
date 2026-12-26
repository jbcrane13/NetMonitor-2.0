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

@Suite("Pro detail enrichment (#876, #880)", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ProDeviceDetailEnrichmentTests {
    @Test func openPageKeepsAllLookupsAliveAndSavesTheirResults() async throws {
        let fixture = try makeFixture()
        let lastSeen = fixture.row.lastSeen
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("latency, maker, hostname and port requests are in flight") { fixture.lookups.allStarted }
        fixture.lookups.release()
        try await waitUntil("all fixture requests returned") { fixture.lookups.allReturned }

        #expect(fixture.lookups.cancelled.isEmpty, "lookups must stay alive while the Pro page is open")
        #expect(fixture.row.lastLatency == 2)
        #expect(fixture.row.latencyHistory == [2])
        #expect(fixture.row.vendor == "Fixture Maker")
        #expect(fixture.row.hostname == "fixture-host.local")
        #expect(fixture.row.openPorts == [22, 443])
        #expect(fixture.row.status == .online)
        #expect(fixture.row.lastSeen == lastSeen)
    }

    @Test func aPortScanThatFinishesLastIsSaved() async throws {
        let fixture = try makeFixture()
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("all requests are in flight") { fixture.lookups.allStarted }
        fixture.lookups.release([.latency, .maker, .hostname])
        try await waitUntil("the other lookups are saved while the port scan is held") {
            fixture.row.lastLatency == 2 && fixture.row.vendor == "Fixture Maker" && fixture.row.hostname == "fixture-host.local"
        }
        try #require(fixture.row.openPorts == nil)
        fixture.lookups.release()
        try await waitUntil("the port scan returned") { fixture.lookups.allReturned }

        #expect(fixture.lookups.cancelled.isEmpty, "the port scan must stay alive after the other lookups")
        #expect(try fixture.savedRow().openPorts == [22, 443])
    }

    @Test(arguments: [nil, [80]])
    func theOtherLookupsDoNotDependOnThePortScan(savedPorts: [Int]?) async throws {
        let fixture = try makeFixture(openPorts: savedPorts)
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("all requests are in flight") { fixture.lookups.allStarted }
        // No port scan runs with ports already saved; without them, it is over first.
        fixture.lookups.release([.ports])
        try await waitUntil("the row has its ports") { fixture.row.openPorts == savedPorts ?? [22, 443] }
        fixture.lookups.release()
        try await waitUntil("the other lookups returned") { fixture.lookups.allReturned }

        #expect(fixture.lookups.cancelled.isEmpty)
        #expect(fixture.row.lastLatency == 2)
        #expect(fixture.row.vendor == "Fixture Maker")
        #expect(fixture.row.hostname == "fixture-host.local")
        #expect(fixture.row.openPorts == savedPorts ?? [22, 443])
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
        try await waitUntil("the saved address returned latency, a hostname and ports") { fixture.lookups.allReturned }

        #expect(fixture.row.status == status)
        #expect(fixture.row.lastSeen == lastSeen)
        #expect(fixture.row.lastLatency == 42)
        #expect(fixture.row.latencyHistory.isEmpty)
        #expect(fixture.row.hostname == nil)
        #expect(fixture.row.openPorts == nil)
        #expect(fixture.row.vendor == "Fixture Maker")
    }

    @Test func closingThePageCancelsLookupsAndDropsTheirLateResults() async throws {
        let fixture = try makeFixture()
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("all requests are in flight before closing") { fixture.lookups.allStarted }
        try #require(fixture.lookups.cancelled.isEmpty, "the page is still open")
        fixture.close()
        try await waitUntil("closure cancels all requests while they are held") { fixture.lookups.allCancelled }
        fixture.lookups.release()
        try await waitUntil("the cancelled services still return their late values") { fixture.lookups.allReturned }

        #expect(fixture.row.lastLatency == nil)
        #expect(fixture.row.vendor == nil)
        #expect(fixture.row.hostname == nil)
        #expect(fixture.row.openPorts == nil)
    }

    @Test func aPathChangeStillRejectsAllLateResults() async throws {
        let fixture = try makeFixture()
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("all requests started on the old path") { fixture.lookups.allStarted }
        fixture.joinClock.noteResume()
        fixture.lookups.release()
        try await waitUntil("all requests returned after the path change") { fixture.lookups.allReturned }

        #expect(fixture.lookups.cancelled.isEmpty)
        #expect(fixture.row.lastLatency == nil)
        #expect(fixture.row.vendor == nil)
        #expect(fixture.row.hostname == nil)
        #expect(fixture.row.openPorts == nil)
    }

    @Test func aScanCanMoveTheRowWithoutAcceptingOldAddressReadings() async throws {
        let fixture = try makeFixture(lastLatency: 42)
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("the old address is being pinged, resolved and scanned") { fixture.lookups.allStarted }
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
        #expect(row.openPorts == nil)
        #expect(fixture.lookups.cancelled.isEmpty)
        #expect(fixture.row.latencyHistory.isEmpty)
    }

    @Test func aScanFillingEmptyFieldsWinsOverTheInFlightLookups() async throws {
        let fixture = try makeFixture()
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("the missing maker, hostname and ports are being looked up") { fixture.lookups.allStarted }
        let observation = DiscoveredDevice(
            ipAddress: fixture.row.ipAddress, hostname: "scan-host.local", vendor: "Scan Maker",
            macAddress: fixture.row.macAddress, latency: nil, discoveredAt: .now, source: .local, openPorts: [80]
        )
        try #require(fixture.coordinator.reconcileScan([observation], profileID: nil))
        let reloaded = try fixture.savedRow()
        try #require(reloaded.hostname == "scan-host.local")
        try #require(reloaded.vendor == "Scan Maker")
        try #require(reloaded.openPorts == [80])

        fixture.lookups.release()
        try await waitUntil("the late maker, hostname and ports returned") { fixture.lookups.allReturned }

        let row = try fixture.savedRow()
        #expect(row.hostname == "scan-host.local")
        #expect(row.vendor == "Scan Maker")
        #expect(row.openPorts == [80])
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
        #expect(row.openPorts == nil)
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
        #expect(row.openPorts == nil)
        #expect(fixture.lookups.cancelled.isEmpty)
        #expect(fixture.row.latencyHistory.isEmpty)
    }

    @Test func aHostnameAndPortsAreDroppedWhenTheRowWasSeenSixteenMinutesAgo() async throws {
        try await checkReplies(lastSeenMinutesAgo: 16, hostname: nil, openPorts: nil)
    }

    @Test func aHostnameAndPortsAreSavedWhenTheRowWasSeenAMinuteAgo() async throws {
        try await checkReplies(lastSeenMinutesAgo: 1, hostname: "fixture-host.local", openPorts: [22, 443])
    }

    private func checkReplies(lastSeenMinutesAgo: TimeInterval, hostname: String?, openPorts: [Int]?) async throws {
        let fixture = try makeFixture()
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("the hostname lookup and the port scan are in flight") { fixture.lookups.allStarted }
        let lastSeen = Date().addingTimeInterval(-lastSeenMinutesAgo * 60)
        fixture.row.lastSeen = lastSeen
        try fixture.container.mainContext.save()
        fixture.lookups.release()
        try await waitUntil("the hostname lookup and the port scan returned") { fixture.lookups.allReturned }

        let row = try fixture.savedRow()
        #expect(fixture.lookups.cancelled.isEmpty)
        #expect(row.status == .online)
        #expect(row.lastSeen == lastSeen)
        #expect(row.hostname == hostname)
        #expect(row.openPorts == openPorts)
    }

    enum AddressOwner: CaseIterable {
        case newer, newerSavedByScan, sameTime, older, otherNetwork, otherAddress, unassigned

        var vetoesWrite: Bool { self == .newer || self == .newerSavedByScan }

        func lastSeen(relativeTo original: Date) -> Date {
            switch self {
            case .sameTime: original
            case .older: original.addingTimeInterval(-1)
            default: original.addingTimeInterval(1)
            }
        }
    }

    @Test(arguments: AddressOwner.allCases)
    func lateHostnameAndPortsRespectNewerAddressOwners(owner: AddressOwner) async throws {
        let fixture = try makeFixture(onKnownNetwork: owner != .unassigned)
        defer {
            fixture.close()
            fixture.lookups.release()
        }

        try await waitUntil("hostname and ports started before the other row was saved") { fixture.lookups.allStarted }
        let original = fixture.row
        let lastSeen = Date().addingTimeInterval(-60)
        original.lastSeen = lastSeen
        try fixture.container.mainContext.save()
        let otherID = try saveOtherAddressOwner(owner, in: fixture)

        let storedBeforeReply = try fixture.savedRow()
        try #require(storedBeforeReply.status == .online && storedBeforeReply.lastSeen == lastSeen)
        try #require(storedBeforeReply.hostname == nil && storedBeforeReply.openPorts == nil)
        try #require(otherID != original.id)
        fixture.lookups.release()
        try await waitUntil("both address replies returned while the page stayed open") { fixture.lookups.allReturned }

        let expectedName = owner.vetoesWrite ? nil : "fixture-host.local"
        let expectedPorts = owner.vetoesWrite ? nil : [22, 443]
        let storedAfterReply = try fixture.savedRow()
        #expect(storedAfterReply.hostname == expectedName)
        #expect(storedAfterReply.openPorts == expectedPorts)
        #expect(original.hostname == expectedName)
        #expect(original.openPorts == expectedPorts)
        #expect(fixture.lookups.cancelled.isEmpty)

        let reader = ModelContext(fixture.container)
        let other = try #require(try reader.fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == otherID })).first)
        #expect(other.hostname == "scan-host.local")
        #expect(other.openPorts == [80])
    }

    private func saveOtherAddressOwner(_ owner: AddressOwner, in fixture: Fixture) throws -> UUID {
        let original = fixture.row
        let mac = "02:00:00:00:00:02"
        let lastSeen = owner.lastSeen(relativeTo: original.lastSeen)
        if owner == .newerSavedByScan {
            // reconcileScan creates its own ModelContext and saves before the page gets either reply.
            let observation = DiscoveredDevice(
                ipAddress: original.ipAddress, hostname: "scan-host.local", vendor: nil, macAddress: mac, latency: nil,
                discoveredAt: lastSeen, source: .local, openPorts: [80]
            )
            try #require(fixture.coordinator.reconcileScan([observation], profileID: original.networkProfileID, now: lastSeen))
            let reader = ModelContext(fixture.container)
            let other = try #require(try reader.fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.macAddress == mac })).first)
            try #require(other.networkProfileID == original.networkProfileID && other.ipAddress == original.ipAddress)
            try #require(other.lastSeen > original.lastSeen)
            return other.id
        }

        var profileID = original.networkProfileID
        if owner == .otherNetwork {
            let profile = try #require(fixture.coordinator.networkProfileManager.addProfile(
                gateway: "192.0.2.254", subnet: "192.0.2.0/24", name: "Other fixture network"
            ))
            profileID = profile.id
            try #require(profileID != original.networkProfileID)
        }
        let other = LocalDevice(
            ipAddress: owner == .otherAddress ? "192.0.2.31" : original.ipAddress, macAddress: mac,
            hostname: "scan-host.local", networkProfileID: profileID
        )
        other.openPorts = [80]
        other.lastSeen = lastSeen
        fixture.container.mainContext.insert(other)
        try fixture.container.mainContext.save()
        return other.id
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
        func close() {
            window.contentView = nil
            window.close()
        }
    }

    private func makeFixture(
        status: DeviceStatus = .online, lastLatency: Double? = nil, macAddress: String = "02:00:00:00:00:01", openPorts: [Int]? = nil,
        onKnownNetwork: Bool = false
    ) throws -> Fixture {
        let stores = DeviceDiscoveryCoordinatorReconcileTests()
        let (container, context) = try stores.makeStore()
        HostedPageStores.keep(container)
        let joinClock = NetworkJoinClock.forTests
        let coordinator = stores.makeCoordinator(context, clock: TestClock(.now), joinClock: joinClock)
        let row = LocalDevice(ipAddress: "192.0.2.30", macAddress: macAddress, status: status, lastLatency: lastLatency)
        if onKnownNetwork {
            let profile = try #require(coordinator.networkProfileManager.addProfile(
                gateway: "192.0.2.1", subnet: "192.0.2.0/24", name: "Fixture network"
            ))
            row.networkProfileID = profile.id
        }
        row.lastSeen = .now
        row.openPorts = openPorts
        context.insert(row)
        try context.save()

        let lookups = HeldDetailLookups(scansPorts: openPorts == nil)
        var detail = ProDeviceDetailView(device: row, makeBonjourScanner: { EmptyDetailBrowser() })
        detail.measureLatency = lookups.measureLatency
        detail.lookupMaker = lookups.lookupMaker
        detail.lookupHostname = lookups.lookupHostname
        detail.scanPorts = lookups.scanPorts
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
        let deadline = ContinuousClock.now + stallTolerance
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
        case latency, maker, hostname, ports
    }

    /// A row with saved ports gets no port scan.
    private let expected: Set<Probe>

    private var started: Set<Probe> = []
    private var returned: Set<Probe> = []
    private(set) var cancelled: Set<Probe> = []
    private var waiters: [Probe: CheckedContinuation<Void, Never>] = [:]
    private var released: Set<Probe> = []

    var addressLookupsStarted: Bool { started == expected.subtracting([.maker]) }
    var addressLookupsReturned: Bool { returned == expected.subtracting([.maker]) }
    var allStarted: Bool { started == expected }
    var allReturned: Bool { returned == expected }
    var allCancelled: Bool { cancelled == expected }

    init(scansPorts: Bool) {
        expected = scansPorts ? Set(Probe.allCases) : [.latency, .maker, .hostname]
    }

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

    func scanPorts(_ host: String) async -> [Int] {
        #expect(host == "192.0.2.30")
        await hold(.ports)
        returned.insert(.ports)
        return [22, 443]
    }

    private func hold(_ probe: Probe) async {
        started.insert(probe)
        await withTaskCancellationHandler {
            if !released.contains(probe) {
                await withCheckedContinuation { waiters[probe] = $0 }
            }
        } onCancel: {
            Task { @MainActor in _ = self.cancelled.insert(probe) }
        }
        if Task.isCancelled {
            cancelled.insert(probe)
        }
    }

    func release(_ probes: [Probe] = Probe.allCases) {
        released.formUnion(probes)
        for probe in probes {
            waiters.removeValue(forKey: probe)?.resume()
        }
    }
}

@MainActor
private final class EmptyDetailBrowser: BonjourDiscoveryServiceProtocol {
    let isBrowseUsable = true
    let discoveredServices: [BonjourService] = []
    let isDiscovering = false

    func discoveryStream(serviceType: String?) -> AsyncStream<BonjourService> {
        AsyncStream { $0.finish() }
    }

    func startDiscovery(serviceType: String?) {}
    func stopDiscovery() {}
    func browsersStarted() async -> Bool { true }
    func resolveService(_ service: BonjourService) async -> BonjourService? { nil }
}
