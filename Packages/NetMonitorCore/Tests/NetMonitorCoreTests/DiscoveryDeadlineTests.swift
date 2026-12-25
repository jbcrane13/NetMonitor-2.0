import Foundation
import NetworkScanKit
import Observation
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

    /// Models a callback that does not respond to task cancellation.
    private actor HeldCallback {
        private var waiter: CheckedContinuation<Void, Never>?
        private(set) var started = false
        private(set) var released = false

        func wait() async {
            started = true
            guard !released else { return }
            await withCheckedContinuation { waiter = $0 }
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

    /// A broken deadline fails promptly instead of stranding the suite.
    private func releaseEventually(_ callbacks: [HeldCallback]) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(for: .seconds(7))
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

    private struct NetworkChangePhase: ScanPhase {
        let id: ScanPhaseID = .arp
        let displayName = "Network change fixture"
        let weight = 1.0
        let initialScan: HeldCallback
        let interveningScan: HeldCallback

        func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            guard let address = context.hosts.first else { return }
            if address == "192.0.2.1" {
                await initialScan.wait()
            }
            if address == "192.0.2.17" {
                await interveningScan.wait()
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

    @Test func latestNetworkChangeScansLastWhenAnotherScanStartsDuringCancellation() async throws {
        let suite = "discovery-latest-network-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = try profile("192.0.2.0")
        let intervening = try profile("192.0.2.16")
        let older = try profile("198.51.100.0")
        let newer = try profile("203.0.113.0")
        let initialHold = HeldCallback()
        let interveningHold = HeldCallback()
        let fallback = releaseEventually([initialHold, interveningHold])
        defer { fallback.cancel() }
        let joinClock = NetworkJoinClock(changes: AsyncStream<String> { $0.finish() })
        joinClock.networkIsCurrent = { _ in true }
        let service = DeviceDiscoveryService(
            userDefaults: defaults, joinClock: joinClock, postScanDeadline: .seconds(1), enrich: { _, _, _ in }
        ) { _, _ in
            let phase = NetworkChangePhase(initialScan: initialHold, interveningScan: interveningHold)
            return ScanPipeline(steps: [.init(phases: [phase], concurrent: false)])
        }

        let running = Task { await service.scanNetwork(profile: initial) }
        let startDeadline = ContinuousClock.now + .seconds(2)
        while await !initialHold.started, ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await initialHold.started)

        let (finishes, finish) = AsyncStream<Void>.makeStream()
        withObservationTracking {
            _ = service.isScanning
        } onChange: {
            // A scan begins as the old one clears isScanning, before the waiting
            // network-change requests get their next main-actor turn.
            Task(priority: .high) { @MainActor in
                await service.scanNetwork(profile: intervening)
                finish.yield(())
                finish.finish()
            }
        }

        let firstChange = Task { @MainActor in
            let secondChange = Task { @MainActor in
                await service.rescanAfterNetworkChange(profile: newer)
            }
            await service.rescanAfterNetworkChange(profile: older)
            return secondChange
        }
        await running.value
        let secondChange = await firstChange.value
        await secondChange.value
        await initialHold.release()
        await interveningHold.release()
        #expect(await AsyncDeadline.run(for: .seconds(2)) {
            var finished = finishes.makeAsyncIterator()
            return await finished.next() != nil
        } == true)
        #expect(service.completedScanToken?.networkID == newer.id)
        #expect(service.completedScanDevices.map(\.ipAddress) == ["203.0.113.1"])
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
