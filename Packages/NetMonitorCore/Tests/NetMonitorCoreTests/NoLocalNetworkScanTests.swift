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
        let clock = NetworkJoinClock(changes: AsyncStream<String> { $0.finish() })
        clock.networkIsCurrent = { _ in true }
        return DeviceDiscoveryService(
            macConnectionService: mac,
            userDefaults: defaults,
            joinClock: clock,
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

    /// A network by its interface's name. Detected, unless `method` says otherwise.
    private func makeNetwork(_ name: String, _ address: String, prefix: Int = 24, method: DiscoveryMethod = .auto) throws -> NetworkProfile {
        let own = try #require(NetworkUtilities.ipv4ToUInt32(address)), mask = UInt32.max << UInt32(32 - prefix)
        return NetworkProfile(
            id: UUID(), interfaceName: name, ipAddress: address,
            network: .init(networkAddress: own & mask, broadcastAddress: own | ~mask, interfaceAddress: own, netmask: mask),
            connectionType: name == "pdp_ip0" ? .cellular : .ethernet, name: name, gatewayIP: address, subnet: "\(address)/\(prefix)",
            isLocal: method == .auto, discoveryMethod: method
        )
    }

    /// #919: without a local network, a detected network is scanned only if it is a VPN's with other addresses.
    @Test(arguments: [
        ("en0", "192.0.2.20", 24, DiscoveryMethod.auto, false), // Left
        ("pdp_ip0", "10.0.0.2", 32, .auto, false),
        ("pdp_ip0", "10.0.0.2", 24, .auto, false),
        ("utun4", "203.0.113.2", 32, .auto, false),
        ("utun4", "203.0.113.2", 24, .auto, true),
        ("utun5", "198.51.100.2", 24, .auto, false), // A VPN that is off
        ("manual-192.0.2.1", "192.0.2.1", 24, .manual, true),
        ("en0", "192.0.2.1", 24, .companion, true)
    ])
    func aNamedNetworkOnCellularAndAVPN(name: String, address: String, prefix: Int, method: DiscoveryMethod, scans: Bool) async throws {
        let mac = FixtureMac()
        var pipelines = 0
        let service = try makeService(mac: mac) { pipelines += 1 }
        service.localInterfaces = { [(name: "pdp_ip0", address: "10.0.0.2"), (name: "utun4", address: "203.0.113.2")] }

        try await service.scanNetwork(profile: makeNetwork(name, address, prefix: prefix, method: method))

        #expect(pipelines == (scans ? 1 : 0) && service.lastScanLackedNetwork == !scans)
        #expect(mac.commands.filter { $0 == .scanDevices }.count == 1, "the Mac is asked once")
        #expect(service.droppedScanCount == 0, "no replacement")
    }

    /// With a VPN on too. `bridge0` is the phone's hotspot here: on a Mac, `bridge100` is a virtual machine's (#1228).
    @Test(arguments: ["en0", "bridge0"])
    func aDetectedNetworkOnALocalInterfaceStillScans(name: String) async throws {
        var pipelines = 0
        let service = try makeService { pipelines += 1 }
        service.localInterfaces = { [(name: "utun4", address: "203.0.113.2"), (name: name, address: "192.0.2.2")] }

        try await service.scanNetwork(profile: makeNetwork(name, "192.0.2.2"))

        #expect(pipelines == 1 && !service.lastScanLackedNetwork)
    }

    /// #919: the app's own rescan after leaving Wi-Fi.
    @Test func movingToCellularClearsTheListAndKeepsTheLastScan() async throws {
        var pipelines = 0
        let service = try makeService { pipelines += 1 }
        service.localInterfaces = { [(name: "en0", address: "192.0.2.2")] }
        try await service.scanNetwork(profile: makeNetwork("en0", "192.0.2.2"))
        let date = service.lastScanDate
        #expect(pipelines == 1 && !service.discoveredDevices.isEmpty)

        service.localInterfaces = { [(name: "pdp_ip0", address: "10.0.0.2")] }
        try await service.rescanAfterNetworkChange(profile: makeNetwork("pdp_ip0", "10.0.0.2"))

        #expect(pipelines == 1, "nothing was probed")
        #expect(service.discoveredDevices.isEmpty && service.lastScanLackedNetwork)
        #expect(service.lastScanDate == date && service.completedScanDevices.map(\.ipAddress) == ["192.0.2.20"])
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
