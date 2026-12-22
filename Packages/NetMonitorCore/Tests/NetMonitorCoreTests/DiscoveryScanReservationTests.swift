import Foundation
import NetworkScanKit
import Testing
@testable import NetMonitorCore

/// #718: one scan at a time. A scan is reserved when it is asked for, not when its task gets as far
/// as the engine, so a second request made in between is ignored instead of running a second
/// pipeline against the same engine.
@Suite("Discovery runs one scan at a time", .serialized)
@MainActor
struct DiscoveryScanReservationTests {
    /// Stays shut until the test opens it, whatever happens to the waiting task: a phase that
    /// doesn't notice cancellation at once.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?
        private var host: String?
        private var found: String?
        private var didWrite = false

        /// The address of a device the held phase reports once it is let go, cancelled or not.
        var finds: String? {
            get { lock.withLock { found } }
            set { lock.withLock { found = newValue } }
        }

        /// Whether the phase has reported that device.
        var wrote: Bool {
            get { lock.withLock { didWrite } }
            set { lock.withLock { didWrite = newValue } }
        }

        /// The first address of the scan held here, once its phase runs.
        var firstHost: String? {
            lock.withLock { host }
        }

        /// Whether a scan is held here now.
        var isHolding: Bool {
            lock.withLock { host != nil && !isOpen }
        }

        func hold(scanOf hosts: [String]) async {
            lock.withLock { host = hosts.first ?? "" }
            await wait()
        }

        func wait() async {
            await withCheckedContinuation { continuation in
                let open = lock.withLock {
                    if !isOpen { waiter = continuation }
                    return isOpen
                }
                if open { continuation.resume() }
            }
        }

        func finish() {
            let waiting = lock.withLock {
                isOpen = true
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume()
        }
    }

    /// Holds the scan open until the test lets it go.
    private struct GatedPhase: ScanPhase, Sendable {
        let id: ScanPhaseID = "reservationFixture"
        let displayName = "Fixture"
        let weight: Double = 1.0
        let gate: Gate

        func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            await gate.hold(scanOf: context.hosts)
            if let found = gate.finds {
                await accumulator.upsert(DiscoveredDevice(ipAddress: found, latency: 1, discoveredAt: Date()))
                gate.wrote = true
            }
            await onProgress(1)
        }
    }

    private final class Scans {
        var started = 0
        var gates: [Gate] = []
        /// What each scan's phase finds, in the order the scans start.
        var finds: [String] = []
    }

    /// A paired Mac whose first command does not return until the test lets it, whatever happens
    /// to the scan sending it: a scan that takes a while to wind down after it is cancelled. (A
    /// cancelled scan leaves the engine at once, so a held phase does not keep its task.)
    private final class SlowMac: MacConnectionServiceProtocol {
        let gate = Gate()
        private(set) var isSending = false
        private var sent = 0
        /// Which command is held: the first is sent before the engine run, the second after it.
        private let held: Int

        init(holding held: Int = 1) {
            self.held = held
        }

        var connectionState: MacConnectionState {
            sent >= held ? .disconnected : .connected
        }

        let lastDeviceList: DeviceListPayload? = nil
        let connectedMacName: String? = nil
        let isBrowsing = false
        let discoveredMacs: [DiscoveredMac] = []

        func send(command: CommandPayload) async {
            sent += 1
            guard sent == held else { return }
            isSending = true
            await gate.wait()
            isSending = false
        }
    }

    private func makeService(
        _ scans: Scans, mac: SlowMac? = nil, grace: Duration = .seconds(30), clock: NetworkJoinClock? = nil
    ) throws -> DeviceDiscoveryService {
        let clock = clock ?? NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        // Every network scanned here is one the phone can reach, so a scan that ends is not dropped.
        clock.networkIsCurrent = { _ in true }
        let defaults = try #require(UserDefaults(suiteName: "discovery-reservation-\(UUID().uuidString)"))
        // Isolated: no Bonjour browsing, name lookups or UniFi inventory around the fixture pipeline.
        return DeviceDiscoveryService(
            macConnectionService: mac, userDefaults: defaults, joinClock: clock, stoppedScanGrace: grace, surroundings: .isolated
        ) { _, _ in
            scans.started += 1
            let gate = Gate()
            gate.finds = scans.gates.count < scans.finds.count ? scans.finds[scans.gates.count] : nil
            scans.gates.append(gate)
            return ScanPipeline(steps: [ScanPipeline.Step(phases: [GatedPhase(gate: gate)], concurrent: false)])
        }
    }

    private static func network(_ third: UInt32, manual: Bool = false) -> NetworkProfile {
        let base: UInt32 = 0x0A00_0000 | (third << 8)
        return NetworkProfile(
            id: UUID(), interfaceName: "en0", ipAddress: "10.0.\(third).7",
            network: NetworkUtilities.IPv4Network(
                networkAddress: base, broadcastAddress: base | 0xFF, interfaceAddress: base | 0x07, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi, name: "Net \(third)", gatewayIP: "10.0.\(third).1", subnet: "10.0.\(third).0/24",
            isLocal: !manual, discoveryMethod: manual ? .manual : .auto
        )
    }

    /// Lets every scan go until `requests` have returned, so a failing run ends too.
    private func end(_ scans: Scans, _ requests: Task<Void, Never>...) async {
        let all = Task {
            for request in requests {
                await request.value
            }
        }
        let opener = Task {
            while !Task.isCancelled {
                scans.gates.forEach { $0.finish() }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        await all.value
        opener.cancel()
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test func twoRequestsAtOnceStartOnePipeline() async throws {
        let scans = Scans()
        let service = try makeService(scans)

        // Both are asked for before either scan's task has run.
        let first = Task { await service.scanNetwork(subnet: "192.0.2") }
        let second = Task { await service.scanNetwork(profile: nil) }
        await waitUntil { scans.started > 0 }
        await second.value
        #expect(scans.started == 1)
        #expect(service.isScanning)

        scans.gates.forEach { $0.finish() }
        await first.value
        #expect(scans.started == 1)
        #expect(!service.isScanning)
    }

    @Test func aScanIsReservedAsSoonAsItIsAskedFor() async throws {
        let scans = Scans()
        let service = try makeService(scans)

        async let scan: Void = service.scanNetwork(subnet: "192.0.2")
        await Task.yield()
        // Asked for, though its task may not have reached the engine yet.
        #expect(service.isScanning || scans.started == 1)
        await waitUntil { scans.started == 1 }
        scans.gates.forEach { $0.finish() }
        await scan
        #expect(!service.isScanning)
    }

    @Test func aStoppedScanWindingDownDoesNotEndTheNextOne() async throws {
        let scans = Scans()
        let service = try makeService(scans)

        let stopped = Task { await service.scanNetwork(subnet: "192.0.2") }
        await waitUntil { scans.started == 1 }
        service.stopScan()
        #expect(!service.isScanning)

        let next = Task { await service.scanNetwork(subnet: "192.0.2") }
        await waitUntil { scans.started == 2 }
        // The stopped scan ends while the next one runs.
        scans.gates[0].finish()
        await stopped.value
        #expect(service.isScanning, "the stopped scan's end is not the running scan's")

        scans.gates[1].finish()
        await next.value
        #expect(!service.isScanning)
    }

    // MARK: - Joining another network

    @Test(.timeLimit(.minutes(1))) func twoNetworkChangesWaitingOnOneScanStartOneScanOfTheLatestNetwork() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac)
        let old = Task { await service.scanNetwork(subnet: "192.0.2") }
        await waitUntil { mac.isSending }

        // Both wait for the old network's scan to wind down.
        let first = Task { await service.rescanAfterNetworkChange(profile: Self.network(1)) }
        try? await Task.sleep(for: .milliseconds(20))
        let latest = Task { await service.rescanAfterNetworkChange(profile: Self.network(2)) }
        try? await Task.sleep(for: .milliseconds(20))
        mac.gate.finish()
        await old.value
        await waitUntil { scans.gates.contains { $0.isHolding } }
        // A second scan would have started by now.
        try? await Task.sleep(for: .milliseconds(50))
        let started = scans.started
        let held = scans.gates.filter(\.isHolding).compactMap(\.firstHost)
        let scanning = service.isScanning
        mac.gate.finish()
        await end(scans, first, latest)

        #expect(started == 1, "one scan for both changes; the old network's, ended before its engine run, starts none")
        #expect(held.count == 1, "one scan owns the engine")
        #expect(held.first?.hasPrefix("10.0.2.") == true, "and it is of the network joined last")
        #expect(scanning)
        #expect(!service.isScanning)
    }

    /// A scan that took the slot behind a stopped one still winding down, and waits for it to
    /// leave, is the scan a network change finds: it is ended, never started, and the network
    /// joined is the only one scanned.
    @Test(.timeLimit(.minutes(1))) func aNetworkChangeEndsAScanThatTookTheSlotBehindAStoppedOne() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac)
        let old = Task { await service.scanNetwork(subnet: "192.0.2") }
        await waitUntil { mac.isSending }
        service.stopScan()
        await old.value

        // Such as a scan someone asked for: it takes the slot and waits for the stopped scan to leave.
        let asked = Asked()
        let queued = Task { asked.outcome = await service.scan(profile: Self.network(9)) }
        await waitUntil { service.isScanning }
        let tookTheSlot = service.isScanning
        let change = Task { await service.rescanAfterNetworkChange(profile: Self.network(2)) }
        await waitUntil { scans.gates.contains { $0.isHolding } }
        let held = scans.gates.filter(\.isHolding).compactMap(\.firstHost)
        let started = scans.started
        mac.gate.finish()
        await end(scans, queued, change)

        #expect(tookTheSlot, "the scan asked for was admitted, not turned away")
        #expect(asked.name == "stopped", "and ended by the network change")
        #expect(started == 1, "it started no pipeline")
        #expect(held.count == 1, "one scan owns the engine")
        #expect(held.first?.hasPrefix("10.0.2.") == true, "the network joined is the one scanned")
        #expect(!service.isScanning)
    }

    /// Wi-Fi left for cellular: there is nothing to scan, but the old network's scan and devices go.
    @Test(.timeLimit(.minutes(1))) func aNetworkChangeWithNothingToScanEndsTheScanAndClearsTheList() async throws {
        let scans = Scans()
        scans.finds = ["10.0.1.20", "10.0.1.21"]
        let service = try makeService(scans)
        await end(scans, Task { await service.scanNetwork(profile: Self.network(1)) })
        #expect(service.discoveredDevices.map(\.ipAddress) == ["10.0.1.20"])
        let old = Task { await service.scanNetwork(profile: Self.network(1)) }
        await waitUntil { scans.started == 2 }

        let change = Task { await service.rescanAfterNetworkChange(profile: Self.network(2), scans: false) }
        await waitUntil { !service.isScanning && service.discoveredDevices.isEmpty }
        // A scan would have started by now.
        try? await Task.sleep(for: .milliseconds(50))
        let started = scans.started
        #expect(!service.isScanning)
        #expect(service.discoveredDevices.isEmpty)
        await end(scans, old, change)

        #expect(started == 2, "no scan in its place")
        #expect(service.discoveredDevices.isEmpty, "the ended scan publishes nothing")
    }

    // MARK: - A stopped scan still winding down

    @Test(.timeLimit(.minutes(1))) func aScanAskedForAfterAStopWaitsForTheStoppedScanToLeave() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac)
        let stopped = Task { await service.scanNetwork(subnet: "192.0.2") }
        await waitUntil { mac.isSending }
        service.stopScan()
        #expect(!service.isScanning, "the stop shows at once")

        let next = Task { await service.scanNetwork(profile: Self.network(2)) }
        try? await Task.sleep(for: .milliseconds(50))
        let startedBeforeTheStoppedScanLeft = scans.started
        let reserved = service.isScanning
        mac.gate.finish()
        await stopped.value
        await waitUntil { scans.gates.contains { $0.isHolding } }
        let held = scans.gates.filter(\.isHolding).compactMap(\.firstHost)
        let started = scans.started
        await end(scans, next)

        #expect(reserved, "the scan asked for is not lost")
        #expect(startedBeforeTheStoppedScanLeft == 0, "but it leaves the engine alone until the stopped scan has left")
        #expect(started == 1, "the stopped scan starts no pipeline once it is let go")
        #expect(held.first?.hasPrefix("10.0.2.") == true)
        #expect(!service.isScanning)
    }

    @Test(.timeLimit(.minutes(1))) func aScanStoppedAfterItsEngineRunKeepsTheNextOneWaitingAndPublishesNothingMore() async throws {
        let scans = Scans()
        let mac = SlowMac(holding: 2)
        let service = try makeService(scans, mac: mac)
        let stopped = Task { await service.scanNetwork(subnet: "192.0.2") }
        await waitUntil { scans.gates.contains { $0.isHolding } }
        scans.gates.first?.finish()
        // Past its engine run, in the step that asks the Mac for its devices.
        await waitUntil { mac.isSending }
        service.stopScan()

        let office = Self.network(2)
        let next = Task { await service.scanNetwork(profile: office) }
        try? await Task.sleep(for: .milliseconds(50))
        let startedBeforeTheStoppedScanLeft = scans.started
        mac.gate.finish()
        await stopped.value
        await waitUntil { scans.gates.count == 2 && scans.gates[1].isHolding }
        let token = service.discoveredDevicesToken
        let completedBeforeTheNextEnded = service.lastScanDate
        await end(scans, next)

        #expect(startedBeforeTheStoppedScanLeft == 1, "the next scan leaves the engine alone until the stopped scan has left")
        #expect(scans.started == 2)
        #expect(completedBeforeTheNextEnded == nil, "the stopped scan is not published as a finished one")
        #expect(token?.networkID == nil || token?.networkID == office.id, "nor under its own token once the next scan runs")
        #expect(service.completedScanToken?.networkID == office.id)
    }

    // MARK: - A manual network's scan ended by a network change

    @Test(.timeLimit(.minutes(1))) func aNetworkChangeDuringAManualNetworksScanReportsThatScanDroppedOnce() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac)
        var dropped: [UUID?] = []
        service.onScanDropped = { dropped.append($0?.id) }
        let office = Self.network(9, manual: true)
        let manual = Task { await service.scanNetwork(profile: office) }
        await waitUntil { mac.isSending }

        let first = Task { await service.rescanAfterNetworkChange(profile: Self.network(1)) }
        try? await Task.sleep(for: .milliseconds(20))
        let latest = Task { await service.rescanAfterNetworkChange(profile: Self.network(2)) }
        try? await Task.sleep(for: .milliseconds(20))
        let droppedCount = service.droppedScanCount
        mac.gate.finish()
        await end(scans, manual, first, latest)

        #expect(dropped == [office.id], "the manual network is owed a scan; the old local network's is not")
        #expect(droppedCount == 1, "so its caller leaves no trace of it")
    }

    @Test(.timeLimit(.minutes(1))) func aNetworkChangeDuringTheOldLocalNetworksScanReportsNoDrop() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac)
        var dropped = 0
        service.onScanDropped = { _ in dropped += 1 }
        let old = Task { await service.scanNetwork(profile: Self.network(1)) }
        await waitUntil { mac.isSending }
        let change = Task { await service.rescanAfterNetworkChange(profile: Self.network(2)) }
        try? await Task.sleep(for: .milliseconds(20))
        mac.gate.finish()
        await end(scans, old, change)

        #expect(dropped == 0, "the new network's scan replaces it")
    }

}

// An extension keeps the suite's body within the type length limit.
extension DiscoveryScanReservationTests {
    // MARK: - A stopped scan's late work

    @Test(.timeLimit(.minutes(1))) func aStoppedScansLatePhaseAddsNothingToTheNextScansDevices() async throws {
        let scans = Scans()
        scans.finds = ["10.0.2.99", "10.0.2.50"]
        let service = try makeService(scans)
        let office = Self.network(2)
        let stopped = Task { await service.scanNetwork(profile: office) }
        await waitUntil { scans.gates.first?.isHolding == true }
        service.stopScan()

        let next = Task { await service.scanNetwork(profile: office) }
        await waitUntil { scans.gates.count == 2 && scans.gates[1].isHolding }
        // The stopped scan's phase only now reports what it found, into the accumulator it was given.
        scans.gates[0].finish()
        await waitUntil { scans.gates[0].wrote }
        await end(scans, stopped, next)

        #expect(scans.gates.count == 2 && scans.gates[0].wrote && scans.gates[1].wrote)
        #expect(service.completedScanDevices.map(\.ipAddress) == ["10.0.2.50"], "only what the next scan itself found")
    }

    @Test(.timeLimit(.minutes(1))) func aStoppedScanThatNeverLeavesDoesNotHoldTheNextOneForever() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac, grace: .milliseconds(50))
        let stuck = Task { await service.scanNetwork(subnet: "192.0.2") }
        await waitUntil { mac.isSending }
        service.stopScan()

        // The stopped scan's command to the Mac never returns.
        let next = Task { await service.scanNetwork(profile: Self.network(2)) }
        await waitUntil { scans.started == 1 }
        let started = scans.started
        let held = scans.gates.first?.firstHost
        // A failing run ends too: without the bound, the next scan only starts once the stuck one leaves.
        if started == 0 {
            mac.gate.finish()
        }
        await end(scans, next)
        let publishedByTheNext = service.completedScanToken
        mac.gate.finish()
        await stuck.value

        #expect(started == 1, "the next scan starts once the wait is over")
        #expect(held?.hasPrefix("10.0.2.") == true)
        #expect(publishedByTheNext != nil)
        #expect(service.completedScanToken == publishedByTheNext, "and the stuck scan, let go at last, changes nothing")
        #expect(!service.isScanning)
    }

    /// A stopped scan stuck in its command to the Mac, and the scan of `network` that started
    /// once the wait for it was over, held at its gate. Nil when that scan did not start.
    private func stuckScanAndItsSuccessor(
        _ scans: Scans, _ mac: SlowMac, on service: DeviceDiscoveryService, network: NetworkProfile
    ) async -> (stuck: Task<Void, Never>, next: Task<Void, Never>)? {
        let stuck = Task { await service.scanNetwork(subnet: "192.0.2") }
        await waitUntil { mac.isSending }
        service.stopScan()
        let next = Task { await service.scanNetwork(profile: network) }
        await waitUntil { scans.gates.first?.isHolding == true }
        guard scans.gates.first?.isHolding == true else {
            mac.gate.finish()
            await end(scans, stuck, next)
            return nil
        }
        return (stuck, next)
    }

    @Test(.timeLimit(.minutes(1))) func aStuckStoppedScanLetGoDuringTheNextScanLeavesItRunning() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac, grace: .milliseconds(50))
        var dropped: [UUID?] = []
        service.onScanDropped = { dropped.append($0?.id) }
        let office = Self.network(2)
        let running = try #require(await stuckScanAndItsSuccessor(scans, mac, on: service, network: office))
        let progress = service.scanProgress, phase = service.scanPhase, listed = service.discoveredDevices.map(\.ipAddress)

        // The stuck scan's command returns while the next scan is in its phase.
        mac.gate.finish()
        await running.stuck.value
        let stillScanning = service.isScanning
        let unchanged = service.scanProgress == progress && service.scanPhase == phase && service.discoveredDevices.map(\.ipAddress) == listed
        let droppedCount = service.droppedScanCount
        scans.finds = []
        await end(scans, running.next)

        #expect(stillScanning, "the next scan keeps the slot")
        #expect(unchanged, "and its progress, phase and list")
        #expect(droppedCount == 0)
        #expect(dropped.isEmpty)
        #expect(scans.started == 1, "the stuck scan started no pipeline of its own")
        #expect(service.completedScanToken?.networkID == office.id, "and the next scan publishes")
        #expect(service.lastScanDate != nil)
        #expect(!service.isScanning)
    }

    @Test(.timeLimit(.minutes(1))) func aNetworkChangeAfterAStuckStoppedScanLeftStillNamesTheRunningScan() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac, grace: .milliseconds(50))
        var dropped: [UUID?] = []
        service.onScanDropped = { dropped.append($0?.id) }
        let office = Self.network(2, manual: true)
        let running = try #require(await stuckScanAndItsSuccessor(scans, mac, on: service, network: office))
        mac.gate.finish()
        await running.stuck.value

        // The slot still names the manual network's scan: a network change counts it as dropped.
        let change = Task { await service.rescanAfterNetworkChange(profile: Self.network(3)) }
        await end(scans, running.next, change)

        #expect(dropped == [office.id])
    }

    @Test(.timeLimit(.minutes(1))) func aNetworkChangeDoesNotWaitForeverForAScanThatNeverLeaves() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac, grace: .milliseconds(50))
        let stuck = Task { await service.scanNetwork(profile: Self.network(1)) }
        await waitUntil { mac.isSending }

        // The old network's scan is in a command to the Mac that never returns.
        let change = Task { await service.rescanAfterNetworkChange(profile: Self.network(2)) }
        await waitUntil { scans.started == 1 }
        let started = scans.started
        let held = scans.gates.first?.firstHost
        // A failing run ends too.
        if started == 0 {
            mac.gate.finish()
        }
        await end(scans, change)
        let published = service.completedScanToken
        mac.gate.finish()
        await stuck.value

        #expect(started == 1, "the network joined is scanned once the wait is over")
        #expect(held?.hasPrefix("10.0.2.") == true)
        #expect(published != nil)
        #expect(service.completedScanToken == published, "and the stuck scan, let go at last, changes nothing")
        #expect(!service.isScanning)
    }

    @Test(.timeLimit(.minutes(1))) func aScanStoppedWhileItReadsItsDevicesPublishesNothing() async throws {
        let scans = Scans()
        let service = try makeService(scans)
        let reading = Gate()
        var reads = 0
        service.afterDeviceSnapshot = {
            reads += 1
            await reading.wait()
        }
        let stopped = Task { await service.scanNetwork(profile: Self.network(2)) }
        await waitUntil { scans.gates.first?.isHolding == true }
        scans.gates[0].finish()
        // Past its engine run: it has read its devices and is about to publish them.
        await waitUntil { reads == 1 }
        let progress = service.scanProgress
        service.stopScan()
        reading.finish()
        await stopped.value

        #expect(reads == 1)
        #expect(service.scanProgress == progress, "a stopped scan moves the progress no further")
        #expect(service.lastScanDate == nil)
    }
}

// MARK: - What became of the scan a caller asked for (#718, review round 7)

extension DiscoveryScanReservationTests {
    private final class Asked {
        var outcome: ScanOutcome?

        var name: String {
            switch outcome {
            case .finished: "finished"
            case .dropped: "dropped"
            case .stopped: "stopped"
            case .notStarted: "notStarted"
            case nil: "none"
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func aScanEndedByANetworkChangeReturnsToItsCallerWhileItsTaskIsStuck() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac, grace: .milliseconds(50))
        let asked = Asked()
        let stuck = Task { asked.outcome = await service.scan(profile: Self.network(1)) }
        await waitUntil { mac.isSending }

        // The network joined is scanned to the end; the old scan's command to the Mac never returns.
        let change = Task { await service.rescanAfterNetworkChange(profile: Self.network(2)) }
        await waitUntil { scans.started == 1 }
        await end(scans, change)
        let published = service.lastScanDate
        await waitUntil { asked.outcome != nil }
        let whileStuck = asked.name
        mac.gate.finish()
        await stuck.value

        #expect(whileStuck == "stopped", "its caller is not kept waiting for the stuck task")
        #expect(asked.name == "stopped", "and the scan that followed is not reported as its own")
        #expect(published != nil)
        #expect(service.lastScanDate == published, "the stuck scan, let go at last, changes nothing")
    }

    /// The command to the Mac returns while the network change still waits for the scan to leave:
    /// the scan was told it is over, so it must not go on to scan and publish.
    @Test(.timeLimit(.minutes(1))) func aScanEndedByANetworkChangePublishesNothingWhenItIsLetGoDuringTheWait() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac, grace: .seconds(20))
        var dropped = 0
        service.onScanDropped = { _ in dropped += 1 }
        let asked = Asked()
        let ended = Task { asked.outcome = await service.scan(profile: Self.network(1)) }
        await waitUntil { mac.isSending }

        let joined = Self.network(2)
        let change = Task { await service.rescanAfterNetworkChange(profile: joined) }
        await waitUntil { asked.outcome != nil }
        mac.gate.finish()
        await waitUntil { scans.gates.contains { $0.isHolding } }
        let held = scans.gates.filter(\.isHolding).compactMap(\.firstHost)
        let publishedBeforeTheJoinedScanEnded = service.lastScanDate
        await end(scans, change)
        await ended.value

        #expect(asked.name == "stopped")
        #expect(scans.started == 1, "only the network joined is scanned")
        #expect(held.first?.hasPrefix("10.0.2.") == true)
        #expect(publishedBeforeTheJoinedScanEnded == nil, "the ended scan published nothing")
        #expect(dropped == 0)
        #expect(service.droppedScanCount == 0)
        #expect(service.completedScanToken?.networkID == joined.id)
    }

    /// The phone joins another network while a scan that has the slot still waits for a stopped
    /// scan to leave: the addresses asked for may be the old network's, so it must not probe them.
    @Test(.timeLimit(.minutes(1))) func aScanAskedForBeforeAJoinProbesNothingWhenItsTurnComesAfterIt() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let clock = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        // The first path update only establishes the path.
        clock.generation.notePathUpdate()
        let service = try makeService(scans, mac: mac, clock: clock)
        var dropped: [UUID?] = []
        service.onScanDropped = { dropped.append($0?.id) }
        let old = Task { await service.scanNetwork(subnet: "192.0.2") }
        await waitUntil { mac.isSending }
        service.stopScan()
        await old.value

        let before = Self.network(1)
        let asked = Asked()
        let queued = Task { asked.outcome = await service.scan(profile: before) }
        await waitUntil { service.isScanning }
        // The join, while it waits for the stopped scan to leave.
        clock.generation.notePathUpdate()
        mac.gate.finish()
        await end(scans, queued)

        #expect(asked.name == "dropped")
        #expect(scans.started == 0, "the old network's addresses are not probed on the new one")
        #expect(dropped == [before.id], "and it is replaced as any dropped scan is")
        #expect(service.lastScanDate == nil)
        #expect(!service.isScanning)
    }

    @Test(.timeLimit(.minutes(1))) func aStoppedScansCallerReturnsWhileItsTaskIsStuck() async throws {
        let scans = Scans()
        let mac = SlowMac()
        let service = try makeService(scans, mac: mac)
        let asked = Asked()
        let stuck = Task { asked.outcome = await service.scan(profile: Self.network(1)) }
        await waitUntil { mac.isSending }

        service.stopScan()
        await waitUntil { asked.outcome != nil }
        let whileStuck = asked.name
        mac.gate.finish()
        await stuck.value

        #expect(whileStuck == "stopped")
        #expect(asked.name == "stopped")
        #expect(service.lastScanDate == nil)
    }

    @Test(.timeLimit(.minutes(1))) func aFinishedScanKeepsItsOwnDateAndDevicesAfterTheNextOne() async throws {
        let scans = Scans()
        scans.finds = ["10.0.1.50", "10.0.2.60"]
        let service = try makeService(scans)
        let first = Asked(), second = Asked(), ignored = Asked()
        let one = Task { first.outcome = await service.scan(profile: Self.network(1)) }
        await waitUntil { scans.gates.first?.isHolding == true }
        ignored.outcome = await service.scan(profile: Self.network(3))
        await end(scans, one)
        let firstDate = service.lastScanDate
        let two = Task { second.outcome = await service.scan(profile: Self.network(2)) }
        await end(scans, two)

        #expect(ignored.name == "notStarted", "asked for during the first")
        #expect(first.outcome?.finished?.date == firstDate)
        #expect(first.outcome?.finished?.devices.map(\.ipAddress) == ["10.0.1.50"])
        #expect(second.outcome?.finished?.devices.map(\.ipAddress) == ["10.0.2.60"])
        #expect(second.outcome?.finished?.date == service.lastScanDate)
        #expect(firstDate != service.lastScanDate)
    }
}
