import Foundation
import NetworkScanKit
import Synchronization
import Testing
@testable import NetMonitorCore

@MainActor
struct DiscoveryDeadlineTests {
    private struct FixturePhase: ScanPhase {
        let id: ScanPhaseID = .arp
        let displayName = "Fixture scan"
        let weight = 1.0
        let ipAddress: String

        func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            await accumulator.upsert(Self.device(ipAddress))
            await onProgress(1)
        }

        static func device(_ ipAddress: String) -> DiscoveredDevice {
            DiscoveredDevice(
                ipAddress: ipAddress, hostname: nil, vendor: nil, macAddress: nil,
                latency: nil, discoveredAt: Date(), source: .local
            )
        }
    }

    /// Models a callback that does not respond to task cancellation. It only records it.
    private actor HeldCallback {
        private var waiter: CheckedContinuation<Void, Never>?
        private(set) var started = false
        private(set) var cancelled = false
        private(set) var released = false

        func wait() async {
            started = true
            await withTaskCancellationHandler {
                guard !released else { return }
                await withCheckedContinuation { waiter = $0 }
            } onCancel: {
                Task { await self.recordCancellation() }
            }
        }

        private func recordCancellation() {
            cancelled = true
        }

        func release() {
            released = true
            waiter?.resume()
            waiter = nil
        }
    }

    private final class HangingMac: MacConnectionServiceProtocol {
        let connectionState: MacConnectionState = .connected
        let lastDeviceList: DeviceListPayload? = nil
        let connectedMacName: String? = nil
        let isBrowsing = false
        let discoveredMacs: [DiscoveredMac] = []
        let action: CommandAction
        let sendCallback: HeldCallback
        private(set) var commands: [CommandAction] = []

        init(action: CommandAction, sendCallback: HeldCallback) {
            self.action = action
            self.sendCallback = sendCallback
        }

        func send(command: CommandPayload) async {
            commands.append(command.action)
            if command.action == action {
                await sendCallback.wait()
            }
        }
    }

    private func makeService(
        defaults: UserDefaults,
        mac: HangingMac? = nil,
        postScanDeadline: Duration = .milliseconds(250),
        nextIP: @escaping @MainActor () -> String = { "192.0.2.20" },
        enrich: @escaping @Sendable (ScanContext, ScanAccumulator, GatewayNameResolver) async -> Void
    ) -> DeviceDiscoveryService {
        DeviceDiscoveryService(
            macConnectionService: mac,
            userDefaults: defaults,
            joinClock: NetworkJoinClock(changes: AsyncStream<String> { $0.finish() }),
            companionSendDeadline: .milliseconds(100),
            postScanDeadline: postScanDeadline,
            enrich: enrich,
            pipelineFactory: { _, _ in
                ScanPipeline(steps: [.init(phases: [FixturePhase(ipAddress: nextIP())], concurrent: false)])
            }
        )
    }

    /// A broken deadline fails promptly instead of stranding the suite: a callback still held
    /// after seven seconds is released, and that fails the test. Cancelling only releases.
    private func releaseEventually(_ callbacks: [HeldCallback]) -> Task<Void, Never> {
        Task {
            if await (try? Task.sleep(for: .seconds(7))) != nil {
                Issue.record("The cleanup had to release a held callback")
            }
            for callback in callbacks {
                await callback.release()
            }
        }
    }

    @Test func stalledPTRStillPublishesAndAllowsAnotherScan() async throws {
        let suite = "discovery-deadline-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let lookup = HeldCallback()
        let fallback = releaseEventually([lookup])
        defer { fallback.cancel() }
        var nextIP = "192.0.2.20"
        let service = makeService(defaults: defaults, nextIP: { nextIP }) { context, accumulator, _ in
            await HostnameIdentityPhase { ip in
                guard ip == "192.0.2.20" else { return nil }
                await lookup.wait()
                return "unifi-pro-max-16-switch.example"
            }.execute(context: context, accumulator: accumulator) { _ in }
        }

        await service.scanNetwork(subnet: "192.0.2")
        #expect(await lookup.started)
        #expect(await !lookup.released)
        #expect(!service.isScanning)
        #expect(service.scanProgress == 1)
        #expect(service.lastScanDate != nil)
        #expect(service.droppedScanCount == 0)
        #expect(service.completedScanDevices.map(\.ipAddress) == ["192.0.2.20"])

        nextIP = "192.0.2.21"
        await service.scanNetwork(subnet: "192.0.2")
        #expect(service.completedScanDevices.map(\.ipAddress) == ["192.0.2.21"])
        await lookup.release()
    }

    @Test func lateEnrichmentCannotWriteIntoANewerScan() async throws {
        let suite = "discovery-late-enrichment-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let firstLookup = HeldCallback()
        let secondLookup = HeldCallback()
        let (writes, write) = AsyncStream<Void>.makeStream()
        let fallback = releaseEventually([firstLookup, secondLookup])
        defer { fallback.cancel() }
        var nextIP = "192.0.2.20"
        let service = makeService(defaults: defaults, postScanDeadline: .seconds(3), nextIP: { nextIP }) { context, accumulator, _ in
            if await accumulator.snapshot().first?.ipAddress == "192.0.2.20" {
                await HostnameIdentityPhase { _ in
                    await firstLookup.wait()
                    return "unifi-pro-max-16-switch.example"
                }.execute(context: context, accumulator: accumulator) { _ in }
                // Also exercise an enrichment phase that writes after cancellation.
                await accumulator.upsert(FixturePhase.device("192.0.2.22"))
                write.yield(())
                write.finish()
            } else {
                await secondLookup.wait()
            }
        }

        await service.scanNetwork(subnet: "192.0.2")
        #expect(await firstLookup.started)
        #expect(await !firstLookup.released)
        #expect(service.completedScanDevices.map(\.ipAddress) == ["192.0.2.20"])

        nextIP = "192.0.2.21"
        let secondScan = Task { await service.scanNetwork(subnet: "192.0.2") }
        let waitDeadline = ContinuousClock.now + .seconds(2)
        while await !secondLookup.started, ContinuousClock.now < waitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await secondLookup.started)
        #expect(service.isScanning)
        await firstLookup.release()
        let finishWrites = Task {
            try? await Task.sleep(for: .seconds(1))
            write.finish()
        }
        var iterator = writes.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        finishWrites.cancel()
        #expect(service.isScanning)
        #expect(service.discoveredDevices.map(\.ipAddress) == ["192.0.2.21"])
        #expect(service.scanProgress == 0.90)

        await secondLookup.release()
        await secondScan.value
        #expect(service.completedScanDevices.map(\.ipAddress) == ["192.0.2.21"])
        #expect(service.completedScanDevices.first?.identity.maker == nil)
        #expect(service.scanProgress == 1)
    }

    /// Waits for `condition`, and says whether it held within five seconds.
    private func becomesTrue(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// Whether `task` ends within five seconds.
    private func ends(_ task: Task<Void, Never>) async -> Bool {
        await AsyncDeadline.run(for: .seconds(5)) {
            await task.value
            return true
        } == true
    }

    /// The address each scan's phase started on, in order.
    private final class StartedScans: Sendable {
        private let addresses = Mutex<[String]>([])
        var all: [String] { addresses.withLock { $0 } }
        func append(_ address: String) { addresses.withLock { $0.append(address) } }
    }

    private struct NetworkChangePhase: ScanPhase {
        let id: ScanPhaseID = .arp
        let displayName = "Network change fixture"
        let weight = 1.0
        let started: StartedScans
        let initialStore: HeldStore
        let interveningStore: HeldStore
        let interveningScan: HeldCallback

        func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            guard let address = context.hosts.first else { return }
            started.append(address)
            if address == "192.0.2.1" {
                await initialStore.hold(accumulator).value
            }
            if address == "192.0.2.17" {
                let hold = interveningStore.hold(accumulator)
                await interveningScan.wait()
                await hold.value
            }
            await accumulator.upsert(FixturePhase.device(address))
            await onProgress(1)
        }
    }

    private func profile(_ subnet: String) throws -> NetworkProfile {
        let prefix = try #require(NetworkUtilities.ipv4ToUInt32(subnet))
        let network = NetworkUtilities.IPv4Network(
            networkAddress: prefix, broadcastAddress: prefix + 15, interfaceAddress: prefix + 2, netmask: 0xffff_fff0
        )
        return NetworkProfile(
            interfaceName: "fixture", ipAddress: NetworkUtilities.uint32ToIPv4(network.interfaceAddress),
            network: network, connectionType: .wifi, name: subnet, gatewayIP: NetworkUtilities.uint32ToIPv4(prefix + 1),
            subnet: "\(subnet)/28", isLocal: false, discoveryMethod: .manual
        )
    }

    /// Two network changes wait for a cancelled scan to end. Before it does, the user stops it and
    /// starts another. The newest change must cancel that one too, or its own scan is refused.
    ///
    /// The first scan is held open so that the other scan's phase really starts: a scan started as
    /// the first one ends is cancelled before its phase runs. The other scan is held open too, once
    /// cancelled, until the older change has given up: it must neither wait for that scan nor start one.
    @Test(.timeLimit(.minutes(1)))
    func latestNetworkChangeScansLastWhenAnotherScanStartsDuringCancellation() async throws {
        let suite = "discovery-latest-network-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = try profile("192.0.2.0")
        let intervening = try profile("192.0.2.16")
        let older = try profile("198.51.100.0")
        let newer = try profile("203.0.113.0")
        let started = StartedScans()
        let initialStore = HeldStore()
        defer { initialStore.release() }
        let interveningStore = HeldStore()
        defer { interveningStore.release() }
        let interveningHold = HeldCallback()
        let fallback = releaseEventually([interveningHold])
        defer { fallback.cancel() }
        let joinClock = NetworkJoinClock(changes: AsyncStream<String> { $0.finish() })
        joinClock.networkIsCurrent = { _ in true }
        let service = DeviceDiscoveryService(
            userDefaults: defaults, joinClock: joinClock, postScanDeadline: .seconds(1), enrich: { _, _, _ in }
        ) { _, _ in
            let phase = NetworkChangePhase(
                started: started, initialStore: initialStore, interveningStore: interveningStore, interveningScan: interveningHold
            )
            return ScanPipeline(steps: [.init(phases: [phase], concurrent: false)])
        }

        let initialScan = Task { await service.scanNetwork(profile: initial) }
        try #require(await becomesTrue { initialStore.isHeld })
        try #require(initialStore.heldOnOwnThread, "The hold must not block one of Swift's shared threads")

        // Once a flag is set, its change is already waiting for the first scan: both run on the
        // main actor, with no suspension between the flag and that wait.
        var olderIsWaiting = false
        let olderChange = Task { @MainActor in
            olderIsWaiting = true
            await service.rescanAfterNetworkChange(profile: older)
        }
        try #require(await becomesTrue { olderIsWaiting })
        var newerIsWaiting = false
        let newerChange = Task { @MainActor in
            newerIsWaiting = true
            await service.rescanAfterNetworkChange(profile: newer)
        }
        try #require(await becomesTrue { newerIsWaiting })

        service.stopScan()
        let interveningScan = Task { await service.scanNetwork(profile: intervening) }
        try #require(await becomesTrue { await interveningHold.started })
        try #require(await becomesTrue { interveningStore.isHeld })
        try #require(interveningStore.heldOnOwnThread, "The hold must not block one of Swift's shared threads")
        #expect(service.isScanning)
        #expect(await !interveningHold.cancelled)
        #expect(started.all == ["192.0.2.1", "192.0.2.17"])

        initialStore.release()
        #expect(await becomesTrue { await interveningHold.cancelled }, "The newest change cancels the scan in between")
        #expect(await ends(olderChange), "The older change doesn't wait for the scan in between")
        #expect(service.isScanning, "The older change must not reset the service or start its own scan")
        interveningStore.release()
        #expect(await ends(newerChange))
        #expect(await !interveningHold.released)
        await interveningHold.release()
        #expect(await ends(interveningScan))
        #expect(await ends(initialScan))

        #expect(!initialStore.timedOut)
        #expect(!interveningStore.timedOut)
        #expect(started.all == ["192.0.2.1", "192.0.2.17", "203.0.113.1"])
        #expect(service.completedScanToken?.networkID == newer.id)
        #expect(service.completedScanDevices.map(\.ipAddress) == ["203.0.113.1"])
        for unpublished in [initial, intervening, older] {
            #expect(service.cachedDevices(for: unpublished).isEmpty)
        }
        #expect(!service.isScanning)
    }

    @Test(arguments: [CommandAction.scanDevices, .refreshDevices])
    func blockedMacSendCannotStopScan(action: CommandAction) async throws {
        let suite = "discovery-blocked-send-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let callback = HeldCallback()
        let mac = HangingMac(action: action, sendCallback: callback)
        let fallback = releaseEventually([callback])
        defer { fallback.cancel() }
        let service = makeService(defaults: defaults, mac: mac, postScanDeadline: .seconds(2)) { context, accumulator, _ in
            await HostnameIdentityPhase { _ in "unifi-pro-max-16-switch.example" }
                .execute(context: context, accumulator: accumulator) { _ in }
        }

        await service.scanNetwork(subnet: "192.0.2")
        #expect(mac.commands == [.scanDevices, .refreshDevices])
        #expect(await callback.started)
        #expect(await !callback.released)
        #expect(!service.isScanning)
        #expect(service.completedScanDevices.map(\.ipAddress) == ["192.0.2.20"])
        #expect(service.completedScanDevices.first?.identity.maker?.value == "Ubiquiti")
        #expect(service.lastScanDate != nil)
        #expect(service.droppedScanCount == 0)
        await callback.release()
    }
}

/// Holds one scan's device store. The scan engine reads the store before it returns, so a
/// cancelled scan can't end until ``release()``. A hold ends after five seconds at most.
///
/// The hold has to block: an actor that only suspends lets the engine's read in. It blocks
/// ``executor``'s own thread, because Swift's shared threads may be needed to release it.
private final class HeldStore: Sendable {
    let executor = HoldExecutor()
    private let semaphore = DispatchSemaphore(value: 0)
    private let state = Mutex((isHeld: false, timedOut: false, onOwnThread: false))

    var isHeld: Bool { state.withLock { $0.isHeld } }
    var timedOut: Bool { state.withLock { $0.timedOut } }
    var heldOnOwnThread: Bool { state.withLock { $0.onOwnThread } }

    /// Starts holding `store`, on a task that starts on the hold's own thread. An executor preference
    /// alone isn't enough: a call to an idle actor stays on the thread it is made from.
    func hold(_ store: ScanAccumulator) -> Task<Void, Never> {
        Task(executorPreference: executor) {
            await store.hold(until: self)
        }
    }

    func release() {
        semaphore.signal()
    }

    fileprivate func block() {
        let onOwnThread = executor.isCurrent
        state.withLock {
            $0.isHeld = true
            $0.onOwnThread = onOwnThread
        }
        if semaphore.wait(timeout: .now() + 5) == .timedOut {
            state.withLock { $0.timedOut = true }
        }
    }
}

/// Runs its jobs on a dispatch queue of its own, not on Swift's shared threads.
private final class HoldExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "DiscoveryDeadlineTests.hold")
    private let key = DispatchSpecificKey<Bool>()

    init() {
        queue.setSpecific(key: key, value: true)
    }

    /// Whether the caller is running on this executor's queue.
    var isCurrent: Bool { DispatchQueue.getSpecific(key: key) == true }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

private extension ScanAccumulator {
    func hold(until store: HeldStore) {
        store.block()
    }
}
