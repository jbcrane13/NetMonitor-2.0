import Foundation
import NetworkScanKit
import Observation
import Synchronization
import Testing
@testable import NetMonitorCore

/// Waits until `condition` holds, at most `timeout`.
@MainActor
private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// #628 PR A: a device observation is saved only if no path update invalidated its token first.
@Suite("Join tokens")
@MainActor
struct JoinTokenTests {
    private func makeClock() -> NetworkJoinClock {
        let (changes, _) = AsyncStream<String>.makeStream()
        let clock = NetworkJoinClock(changes: changes)
        clock.networkIsCurrent = { _ in true }
        return clock
    }

    /// Lead verification on #633: until an app sets the network check (a background task or intent
    /// launched without the scene), a token naming a network is not current.
    @Test func anUnsetNetworkCheckFailsClosed() {
        let (changes, _) = AsyncStream<String>.makeStream()
        let clock = NetworkJoinClock(changes: changes)
        #expect(!clock.isCurrent(clock.token(for: UUID())))
        #expect(clock.isCurrent(clock.token(for: nil)))
    }

    @Test func aTokenStaysCurrentWithoutAPathUpdate() {
        let clock = makeClock()
        let network = UUID()
        let token = clock.token(for: network)
        #expect(token.networkID == network)
        #expect(clock.isCurrent(token))
    }

    @Test func aChangedPathNotifiesAReaderOfTheJoinTime() async {
        let paths = ["satisfied|wifi-en0", "satisfied|wifi-en0", "unsatisfied"]
        let index = Mutex(0), told = Mutex(false)
        let time = Mutex(Date(timeIntervalSince1970: 0))
        let joined = Date(timeIntervalSince1970: 60)
        let changes = AsyncStream<String>(unfolding: {
            index.withLock { next in
                guard next < paths.count else { return nil }
                if next == 2 {
                    #expect(!told.withLock { $0 }, "The first and repeated reports leave the reader alone")
                    time.withLock { $0 = joined }
                }
                defer { next += 1 }
                return paths[next]
            }
        })
        let join = NetworkJoinClock(changes: changes) { time.withLock { $0 } }
        withObservationTracking { _ = join.joinedAt } onChange: { told.withLock { $0 = true } }
        await waitUntil { join.joinedAt == joined }
        #expect(join.joinedAt == joined)
        #expect(told.withLock { $0 }, "An unsatisfied path notifies the reader")
    }

    @Test func thePathTheAppStartedOnDoesNotInvalidate() {
        let clock = makeClock()
        let token = clock.token(for: nil)
        // The monitor's first report is the launch path, already covered by the clock's start.
        clock.generation.notePathUpdate()
        #expect(clock.isCurrent(token))
    }

    @Test func everyLaterPathUpdateInvalidatesEvenWithTheSameKey() {
        let clock = makeClock()
        clock.generation.notePathUpdate()
        let token = clock.token(for: nil)
        // Counted on the monitor's queue whatever the path key: a same-subnet move can keep it.
        clock.generation.notePathUpdate()
        #expect(!clock.isCurrent(token))
        let next = clock.token(for: nil)
        #expect(clock.isCurrent(next))
    }

    @Test func aResumeInvalidates() {
        let clock = makeClock()
        let token = clock.token(for: nil)
        clock.noteResume()
        #expect(!clock.isCurrent(token))
    }

    @Test func noTokenIsNeverCurrent() {
        #expect(!makeClock().isCurrent(nil))
    }

    @Test func aListFromBeforeThisLaunchIsNeverCurrent() {
        #expect(!makeClock().isCurrent(.unverified))
    }

    /// Lead review on #633: a token's network must still be where the device is at commit.
    @Test func aTokenForANetworkTheDeviceLeftIsNotCurrent() {
        let clock = makeClock()
        let home = UUID()
        var current = home
        clock.networkIsCurrent = { $0 == current }
        let token = clock.token(for: home)
        #expect(clock.isCurrent(token))
        current = UUID()
        #expect(!clock.isCurrent(token))
        #expect(clock.isCurrent(clock.token(for: nil)))
    }

    /// One guard for Ask's marker too: a scan establishes the network only with its token current.
    @Test func aScanEstablishesTheNetworkOnlyWithItsTokenCurrent() {
        let clock = makeClock()
        let token = clock.token(for: nil)
        clock.noteResume()
        clock.scanReconciled(token, at: Date(timeIntervalSince1970: 30))
        #expect(clock.establishedAt == nil)
        clock.scanReconciled(clock.token(for: nil), at: Date(timeIntervalSince1970: 60))
        #expect(clock.establishedAt == Date(timeIntervalSince1970: 60))
    }

    /// The counter is written on the path monitor's queue and read on the main actor.
    @Test func anUpdateFromAnotherThreadIsSeenAtTheNextCheck() async {
        let clock = makeClock()
        clock.generation.notePathUpdate()
        let token = clock.token(for: nil)
        let generation = clock.generation
        await Task.detached { generation.notePathUpdate() }.value
        #expect(!clock.isCurrent(token))
    }
}

@Suite("Replacement scans")
@MainActor
struct ReplacementScansTests {
    /// A sleep that returns when the test lets it.
    final class Gate: @unchecked Sendable {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private let lock = NSLock()
        var waiting: Int { lock.withLock { waiters.count } }

        func sleep() async {
            await withCheckedContinuation { continuation in
                lock.withLock { waiters.append(continuation) }
            }
        }

        func release() {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                defer { waiters = [] }
                return waiters
            }
            all.forEach { $0.resume() }
        }
    }

    private func sleeping(_ gate: Gate) async {
        await waitUntil { gate.waiting > 0 }
    }

    @Test func aDroppedScanIsReplacedOnceThePathIsQuiet() async {
        let generation = JoinGeneration()
        let gate = Gate()
        let replacements = ReplacementScans(generation: generation) { _ in await gate.sleep() }
        var started = 0
        #expect(replacements.scanDropped { started += 1
        return true
        })
        await sleeping(gate)
        gate.release()
        await waitUntil { started == 1 }
        #expect(started == 1)
    }

    @Test func itWaitsWhileThePathKeepsChanging() async {
        let generation = JoinGeneration()
        generation.notePathUpdate()
        let gate = Gate()
        let replacements = ReplacementScans(generation: generation) { _ in await gate.sleep() }
        var started = 0
        replacements.scanDropped { started += 1
        return true
        }
        await sleeping(gate)
        generation.notePathUpdate()
        gate.release()
        // Another update arrived during the quiet period: it sleeps again instead of starting.
        await sleeping(gate)
        #expect(started == 0)
        gate.release()
        await waitUntil { started == 1 }
        #expect(started == 1)
    }

    @Test func atMostTwoAttemptsPerChainAndARawUpdateDoesNotReset() async {
        let generation = JoinGeneration()
        let gate = Gate()
        let replacements = ReplacementScans(generation: generation) { _ in await gate.sleep() }
        var started = 0
        for attempt in 1...2 {
            #expect(replacements.scanDropped { started += 1
            return true
            })
            await sleeping(gate)
            gate.release()
            await waitUntil { started == attempt }
        }
        generation.notePathUpdate()
        generation.notePathUpdate()
        #expect(!replacements.scanDropped { started += 1
        return true
        })
        #expect(started == 2)
    }

    /// Lead verification on #633: a replacement that couldn't start (the app left the foreground)
    /// doesn't spend an attempt.
    @Test func anAttemptThatCouldNotStartIsNotSpent() async {
        let generation = JoinGeneration()
        let gate = Gate()
        let replacements = ReplacementScans(generation: generation) { _ in await gate.sleep() }
        var asked = 0
        replacements.scanDropped {
            asked += 1
            return false
        }
        await sleeping(gate)
        gate.release()
        await waitUntil { asked == 1 && replacements.attempts == 0 }
        #expect(replacements.attempts == 0)
    }

    @Test func aCommitStartsANewChain() async {
        let generation = JoinGeneration()
        let gate = Gate()
        let replacements = ReplacementScans(generation: generation) { _ in await gate.sleep() }
        var started = 0
        for attempt in 1...2 {
            replacements.scanDropped { started += 1
            return true
            }
            await sleeping(gate)
            gate.release()
            await waitUntil { started == attempt }
        }
        replacements.reset()
        #expect(replacements.scanDropped { started += 1
        return true
        })
        await sleeping(gate)
        gate.release()
        await waitUntil { started == 3 }
        #expect(started == 3)
    }

    /// Devin review on #633: a scan that saves while a replacement waits makes it unneeded.
    @Test func aResetCancelsAWaitingReplacement() {
        let generation = JoinGeneration()
        let replacements = ReplacementScans(generation: generation) { _ in try? await Task.sleep(for: .seconds(30)) }
        var started = 0
        replacements.scanDropped { started += 1
        return true
        }
        replacements.reset()
        #expect(started == 0)
        #expect(replacements.attempts == 0)
        // A new chain can schedule again at once.
        #expect(replacements.scanDropped { started += 1
        return true
        })
        #expect(replacements.attempts == 1)
    }

    @Test func dropsWhileOneIsPendingAreCoalesced() async {
        let generation = JoinGeneration()
        let gate = Gate()
        let replacements = ReplacementScans(generation: generation) { _ in await gate.sleep() }
        var started = 0
        replacements.scanDropped { started += 1
        return true
        }
        replacements.scanDropped { started += 1
        return true
        }
        await sleeping(gate)
        gate.release()
        await waitUntil { started == 1 }
        #expect(started == 1)
        #expect(replacements.attempts == 1)
    }
}

@Suite("Progressive latency")
struct ProgressiveLatencyTests {
    @Test func aLatencyFromTheRunningScanShowsForAnOnlineRowWithoutBeingSaved() {
        let network = UUID()
        let now = Date(timeIntervalSince1970: 10_000)
        let row = LocalDevice(ipAddress: "192.168.1.20", macAddress: "00:11:22:33:44:55", status: .online, networkProfileID: network)
        row.lastLatency = 40
        let presence = PresenceSnapshot(lastScans: [network: now], now: now)
        #expect(presence.currentLatency(row) == 40)
        let progressive = presence.withProgressiveLatency([row.id: 3])
        #expect(progressive.currentLatency(row) == 3)
        #expect(row.lastLatency == 40)
    }

    @Test func anOfflineRowShowsNoLatency() {
        let network = UUID()
        let now = Date(timeIntervalSince1970: 10_000)
        let row = LocalDevice(ipAddress: "192.168.1.20", macAddress: "", status: .offline, networkProfileID: network)
        let presence = PresenceSnapshot(lastScans: [network: now], now: now).withProgressiveLatency([row.id: 3])
        #expect(presence.currentLatency(row) == nil)
    }
}

/// #628 (lead review on #633): the iPhone's commit point. A scan whose token goes stale while it
/// runs is not published, cached or saved; its list and token go back to what they were.
@Suite("Discovery drops a stale scan", .serialized)
@MainActor
struct DiscoveryDropTests {
    /// Answers one device and, the first time, simulates a path update while it runs.
    private struct FixturePhase: ScanPhase, Sendable {
        let id: ScanPhaseID = "joinTokenFixture"
        let displayName = "Fixture"
        let weight: Double = 1.0
        let generation: JoinGeneration
        let changesPath: @Sendable () -> Bool

        func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            // Maker and model are already known, so the scan's identity step asks no resolver
            // (no PTR query, no UDP/53 to the gateway) for this device.
            await accumulator.upsert(DiscoveredDevice(
                ipAddress: "192.0.2.20", hostname: "uitest-printer.local", vendor: "Brother", macAddress: "00:1B:A9:00:00:20",
                latency: 4, discoveredAt: Date(), source: .local,
                identity: DeviceIdentity(
                    maker: IdentityValue("Brother", source: .upnp),
                    model: IdentityValue("HL-L2350DW", source: .upnp)
                )
            ))
            if changesPath() {
                generation.notePathUpdate()
            }
            await onProgress(1)
        }
    }

    private struct FixedInventory: UniFiNetworkServiceProtocol {
        let entries: [UniFiInventoryEntry]
        func inventory() async -> [UniFiInventoryEntry] { entries }
    }

    private func makeService(
        defaults: UserDefaults, clock: NetworkJoinClock, changesPath: @escaping @Sendable () -> Bool = { false },
        inventory: [UniFiInventoryEntry] = []
    ) -> DeviceDiscoveryService {
        let generation = clock.generation
        return DeviceDiscoveryService(
            userDefaults: defaults, joinClock: clock, unifiInventory: FixedInventory(entries: inventory)
        ) { _, _ in
            ScanPipeline(steps: [.init(
                phases: [FixturePhase(generation: generation, changesPath: changesPath)], concurrent: false
            )])
        }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        func takeFirst() -> Bool {
            lock.withLock {
                defer { value = false }
                return value
            }
        }
    }

    @Test func aScanSpanningAPathUpdateIsDroppedAndTheNextIsPublished() async throws {
        let (changes, _) = AsyncStream<String>.makeStream()
        let clock = NetworkJoinClock(changes: changes)
        clock.generation.notePathUpdate()
        let first = Flag()
        let defaults = try #require(UserDefaults(suiteName: "discovery-drop-\(UUID().uuidString)"))
        let service = makeService(defaults: defaults, clock: clock, changesPath: { first.takeFirst() })
        var drops = 0
        service.onScanDropped = { _ in drops += 1 }

        await service.scanNetwork(subnet: "192.0.2")
        #expect(drops == 1)
        #expect(service.droppedScanCount == 1)
        #expect(service.lastScanDate == nil)
        #expect(service.completedScanDevices.isEmpty)
        #expect(service.discoveredDevices.isEmpty)
        #expect(service.discoveredDevicesToken == .unverified)

        await service.scanNetwork(subnet: "192.0.2")
        #expect(service.droppedScanCount == 1)
        #expect(service.lastScanDate != nil)
        #expect(service.completedScanDevices.map(\.ipAddress) == ["192.0.2.20"])
        #expect(clock.isCurrent(service.completedScanToken))
        #expect(clock.isCurrent(service.discoveredDevicesToken))
    }

    @Test func aScanTakesNamesFromTheFixedUniFiInventory() async throws {
        let clock = NetworkJoinClock(changes: AsyncStream<String> { $0.finish() })
        clock.generation.notePathUpdate()
        let defaults = try #require(UserDefaults(suiteName: "discovery-unifi-\(UUID().uuidString)"))
        let service = makeService(defaults: defaults, clock: clock, inventory: [
            UniFiInventoryEntry(ipAddress: "192.0.2.20", name: "Office Printer", model: nil, macAddress: nil, isUniFiDevice: false)
        ])

        await service.scanNetwork(subnet: "192.0.2")

        let device = try #require(service.completedScanDevices.first { $0.ipAddress == "192.0.2.20" })
        #expect(device.identity.friendlyName == IdentityValue("Office Printer", source: .unifi))
    }

    /// Lead verification on #633: a published scan whose token goes stale before it is saved is
    /// retracted as dropped: the last scan date, completed list and cache go back, and the same
    /// "dropped" signal fires with the network it scanned.
    @Test func aPublishedScanRetractedBeforeItIsSavedLeavesNoTrace() async throws {
        let (changes, _) = AsyncStream<String>.makeStream()
        let clock = NetworkJoinClock(changes: changes)
        clock.generation.notePathUpdate()
        let defaults = try #require(UserDefaults(suiteName: "discovery-retract-\(UUID().uuidString)"))
        let service = makeService(defaults: defaults, clock: clock)
        var dropped: [String?] = []
        service.onScanDropped = { dropped.append($0?.name) }

        await service.scanNetwork(subnet: "192.0.2")
        let first = try #require(service.lastScanDate)
        let firstToken = try #require(service.completedScanToken)
        #expect(!service.retractScan(firstToken), "A current scan isn't retracted")

        await service.scanNetwork(subnet: "192.0.2")
        let token = try #require(service.completedScanToken)
        #expect(service.lastScanDate != first)
        clock.noteResume()
        #expect(service.retractScan(token))
        #expect(service.lastScanDate == first)
        #expect(service.completedScanToken == firstToken)
        #expect(service.droppedScanCount == 1)
        #expect(dropped == [nil])
    }
}
