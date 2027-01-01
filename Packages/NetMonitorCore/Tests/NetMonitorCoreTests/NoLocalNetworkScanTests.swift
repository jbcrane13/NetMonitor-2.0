import Foundation
import NetworkScanKit
import Testing
@testable import NetMonitorCore

/// #777: with no local network a scan probes nothing, and says why.
@MainActor
struct NoLocalNetworkScanTests {
    private struct FixturePhase: ScanPhase {
        let id: ScanPhaseID = .arp
        let displayName = "Fixture scan"
        let weight = 1.0
        /// The phase stays running until this stream ends.
        var hold: AsyncStream<Void>?

        func execute(context _: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            if let hold {
                for await _ in hold {}
            }
            await accumulator.upsert(DiscoveredDevice(
                ipAddress: "192.0.2.20", hostname: nil, vendor: nil, macAddress: nil, latency: nil, discoveredAt: Date(), source: .local
            ))
            await onProgress(1)
        }
    }

    private final class FixtureMac: MacConnectionServiceProtocol {
        var connectionState: MacConnectionState = .connected
        /// A Mac that never answers: `send` returns only when `release` is called.
        var neverAnswers = false
        private var held: CheckedContinuation<Void, Never>?
        let lastDeviceList: DeviceListPayload? = DeviceListPayload(devices: [])
        let connectedMacName: String? = nil
        let isBrowsing = false
        let discoveredMacs: [DiscoveredMac] = []
        private(set) var commands: [CommandAction] = []

        /// Lets a held `send` return. Safe to call twice: a continuation resumed twice traps.
        func release() {
            let waiting = held
            held = nil
            waiting?.resume()
        }

        func send(command: CommandPayload) async {
            commands.append(command.action)
            if neverAnswers {
                await withCheckedContinuation { held = $0 }
            }
        }
    }

    private func makeService(
        mac: FixtureMac? = nil, hold: AsyncStream<Void>? = nil, probed: @escaping @MainActor () -> Void
    ) throws -> DeviceDiscoveryService {
        let suite = "NoLocalNetworkScanTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return DeviceDiscoveryService(
            macConnectionService: mac,
            userDefaults: defaults,
            joinClock: NetworkJoinClock(changes: AsyncStream<String> { $0.finish() }),
            postScanDeadline: .seconds(1),
            enrich: { _, _, _ in },
            pipelineFactory: { _, _ in
                probed()
                return ScanPipeline(steps: [.init(phases: [FixturePhase(hold: hold)], concurrent: false)])
            }
        )
    }

    @Test func aScanWithNoLocalNetworkProbesNothingAndKeepsTheLastScan() async throws {
        let mac = FixtureMac()
        var pipelines = 0
        let service = try makeService(mac: mac) { pipelines += 1 }
        service.localInterfaces = { [(name: "en0", address: "192.0.2.1")] }
        await service.scanNetwork(subnet: nil)
        let date = service.lastScanDate, devices = service.completedScanDevices, commands = mac.commands
        #expect(pipelines == 1 && !devices.isEmpty && !service.lastScanLackedNetwork)

        // Only cellular and a VPN left.
        service.localInterfaces = {
            [(name: "pdp_ip0", address: "10.0.0.2"), (name: "utun3", address: "100.64.0.2")]
        }
        await service.scanNetwork(profile: nil)

        #expect(service.lastScanLackedNetwork)
        #expect(pipelines == 1, "nothing was probed")
        #expect(mac.commands == commands + [.scanDevices], "the Mac is asked once")
        #expect(service.lastScanDate == date)
        #expect(service.completedScanDevices.map(\.ipAddress) == devices.map(\.ipAddress))
        #expect(service.discoveredDevices.map(\.ipAddress) == devices.map(\.ipAddress))
        #expect(!service.lastScanIsCurrent, "a caller counts no scan")
        #expect(!service.isScanning)
    }

    @Test func aMacThatIsNotConnectedIsSentNothing() async throws {
        let mac = FixtureMac()
        mac.connectionState = .disconnected
        var pipelines = 0
        let service = try makeService(mac: mac) { pipelines += 1 }
        service.localInterfaces = { [] }

        await service.scanNetwork(profile: nil)

        #expect(service.lastScanLackedNetwork && pipelines == 0)
        #expect(mac.commands.isEmpty)
    }

    @Test func aMacThatNeverAnswersDoesNotHoldTheReturn() async throws {
        let mac = FixtureMac()
        mac.neverAnswers = true
        let service = try makeService(mac: mac) {}
        service.localInterfaces = { [] }
        // Just above the service's 2 s send deadline: a later return fails instead of hanging.
        let watchdog = Task {
            guard await (try? Task.sleep(for: .seconds(3))) != nil else { return }
            Issue.record("The scan waited for a Mac that never answers")
            mac.release()
        }

        await service.scanNetwork(profile: nil)
        watchdog.cancel()

        #expect(service.lastScanLackedNetwork)
        #expect(mac.commands == [.scanDevices])
        mac.release()
    }

    /// A request made while a scan runs returns at once; it must not report the earlier refusal.
    @Test func aRefusalIsNotReportedWhileALaterScanRuns() async throws {
        let (hold, letGo) = AsyncStream<Void>.makeStream()
        let service = try makeService(hold: hold) {}
        service.localInterfaces = { [] }
        await service.scanNetwork(profile: nil)
        #expect(service.lastScanLackedNetwork)

        service.localInterfaces = { [(name: "en0", address: "192.0.2.1")] }
        let scan = Task { await service.scanNetwork(profile: nil) }
        while !service.isScanning {
            await Task.yield()
        }
        await service.scanNetwork(profile: nil)

        #expect(service.isScanning)
        #expect(!service.lastScanLackedNetwork)
        letGo.finish()
        await scan.value
    }

    @Test func aWiredAddressWithNothingOnEn0StillScans() async throws {
        var pipelines = 0
        let service = try makeService { pipelines += 1 }
        service.localInterfaces = { [(name: "en1", address: "192.168.1.20")] }

        await service.scanNetwork(profile: nil)

        #expect(pipelines == 1 && !service.lastScanLackedNetwork)
    }

    @Test(arguments: [
        ("en0", "192.168.1.20", true),
        ("en1", "192.168.1.20", true),
        ("bridge0", "192.168.1.20", true),
        ("bridge100", "192.168.64.1", false), // A virtual machine's: these tests run on a Mac (#1228).
        ("en0", "169.254.7.7", false),
        ("pdp_ip0", "10.0.0.2", false),
        ("utun3", "100.64.0.2", false),
        ("lo0", "127.0.0.1", false)
    ])
    func onlyAGivenAddressOnALocalInterfaceCounts(name: String, address: String, counts: Bool) {
        #expect(NetworkUtilities.hasLocalNetwork([(name: name, address: address)]) == counts)
    }
}
