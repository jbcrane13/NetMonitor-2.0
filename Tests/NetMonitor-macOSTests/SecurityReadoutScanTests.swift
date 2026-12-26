import Foundation
import SwiftData
import Testing
import NetMonitorCore
import NetworkScanKit
@testable import NetMonitor_macOS

// MARK: - #454: a probed open port becomes a security finding

@Suite("Security readout from a scan (#454)", .serialized)
@MainActor
struct SecurityReadoutScanTests {
    /// The quick scan probes a security-rule port (telnet), the coordinator saves it to
    /// `openPorts`, and the readout's rule table turns the saved row into a finding.
    @Test func aProbedTelnetPortBecomesASecurityFinding() async throws {
        let scan = try ScanFixture()
        await scan.run(QuickPortScanPhase(checker: { _, port, _ in port == 23 }))

        let device = try scan.camera()
        #expect(device.openPorts == [23])
        #expect(SecurityRuleTable.findings(for: [device]).map(\.title) == ["Telnet port 23 is open"])
    }

    // MARK: - #548: a port the scan probed and found closed is forgotten

    /// Telnet was saved open; the next scan probes it and gets no connection. The device no longer
    /// lists it and the readout has no telnet finding. Port 9000, which the quick scan never
    /// probes, keeps its last known state.
    @Test func aPortTheScanFoundClosedIsForgottenWithItsFinding() async throws {
        let scan = try ScanFixture(savedPorts: [23, 80, 9000])
        await scan.run(QuickPortScanPhase(checker: { _, port, _ in port == 80 }))

        let device = try scan.camera()
        #expect(device.openPorts == [80, 9000])
        #expect(SecurityRuleTable.findings(for: [device]).map(\.title) == ["HTTP admin page port 80 is open"])
    }

    /// Nothing open any more: every saved quick-scan port goes, and with it every finding.
    @Test func aDeviceWithEveryProbedPortClosedHasNoFindings() async throws {
        let scan = try ScanFixture(savedPorts: [23, 80])
        await scan.run(QuickPortScanPhase(checker: { _, _, _ in false }))

        let device = try scan.camera()
        #expect(device.openPorts?.isEmpty != false)
        #expect(SecurityRuleTable.findings(for: [device]).isEmpty)
    }

    /// The camera answered the scan (ARP) but gave no TCP answer on any port: a sleep proxy, or a
    /// stalled link. Timeouts say nothing about the ports, so every saved port and finding stays.
    @Test func aHostThatGaveNoTCPAnswerKeepsItsPortsAndFindings() async throws {
        let scan = try ScanFixture(savedPorts: [23, 80])
        await scan.run(QuickPortScanPhase(prober: { _, _, _ in .noAnswer }))

        let device = try scan.camera()
        #expect(device.openPorts == [23, 80])
        #expect(SecurityRuleTable.findings(for: [device]).map(\.title) == ["Telnet port 23 is open", "HTTP admin page port 80 is open"])
    }

    /// Telnet was refused (the host reset the connection) and every other probe timed out: only
    /// telnet is forgotten.
    @Test func onlyARefusedPortIsForgottenWhenTheRestTimedOut() async throws {
        let scan = try ScanFixture(savedPorts: [23, 80])
        await scan.run(QuickPortScanPhase(prober: { _, port, _ in port == 23 ? .refused : .noAnswer }))

        let device = try scan.camera()
        #expect(device.openPorts == [80])
        #expect(SecurityRuleTable.findings(for: [device]).map(\.title) == ["HTTP admin page port 80 is open"])
    }

    /// The port phase hit its deadline before it finished the device: nothing was probed, so the
    /// saved telnet port and its finding stay.
    @Test func aPortPhaseThatTimedOutForgetsNothing() async throws {
        let scan = try ScanFixture(savedPorts: [23])
        await scan.run(QuickPortScanPhase(checker: { _, _, _ in
            try? await Task.sleep(for: .seconds(30))
            return false
        }, timeout: .milliseconds(200)))

        let device = try scan.camera()
        #expect(device.openPorts == [23])
        #expect(SecurityRuleTable.findings(for: [device]).map(\.title) == ["Telnet port 23 is open"])
    }

    /// The scan didn't reach the camera (another device answered): an unreached device is not
    /// "all ports closed".
    @Test func aDeviceTheScanDidNotReachKeepsItsPorts() async throws {
        let scan = try ScanFixture(savedPorts: [23], found: false)
        await scan.run(QuickPortScanPhase(checker: { _, _, _ in false }))

        let device = try scan.camera()
        #expect(device.openPorts == [23])
        #expect(SecurityRuleTable.findings(for: [device]).map(\.title) == ["Telnet port 23 is open"])
    }

    /// Only in the ARP cache (no answer this scan): its probes say nothing, so it keeps its ports.
    @Test func aCachedDeviceKeepsItsPorts() async throws {
        let scan = try ScanFixture(savedPorts: [23], cached: true)
        await scan.run(QuickPortScanPhase(checker: { _, _, _ in false }))

        let device = try scan.camera()
        #expect(device.openPorts == [23])
    }
}

/// A coordinator over an in-memory store, optionally holding the camera's saved row, whose scan is
/// the camera phase (plus another device), the given port phase, then a latency phase as in the
/// real pipeline.
@MainActor
private struct ScanFixture {
    let context: ModelContext
    let container: ModelContainer

    init(savedPorts: [Int]? = nil, found: Bool = true, cached: Bool = false) throws {
        let schema = Schema([LocalDevice.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        container = try ModelContainer(for: schema, configurations: [config])
        context = container.mainContext
        if let savedPorts {
            context.insert(LocalDevice(
                ipAddress: CameraPhase.ip, macAddress: CameraPhase.mac, hostname: "camera.local", deviceType: .camera,
                openPorts: savedPorts
            ))
            try context.save()
        }
        self.found = found
        self.cached = cached
    }

    private let found: Bool
    private let cached: Bool

    func run(_ portPhase: QuickPortScanPhase) async {
        let found = found, cached = cached
        let coordinator = DeviceDiscoveryCoordinator(
            modelContext: context,
            bonjourScanner: BonjourDiscoveryService(),
            networkProfileManager: NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [] }),
            localInterfaces: { [("en1", "192.0.2.10")] },
            pipelineFactory: { _ in
                ScanPipeline(steps: [
                    ScanPipeline.Step(phases: [CameraPhase(found: found, cached: cached)], concurrent: false),
                    ScanPipeline.Step(phases: [portPhase], concurrent: false),
                    ScanPipeline.Step(phases: [LatencyPhase()], concurrent: false)
                ])
            },
            portChecker: { _, _, _ in false },
            scanHistory: .forTesting(),
            dispatcher: DeviceEventDispatcher(),
            joinClock: .forTests
        )

        coordinator.startScan()
        let deadline = ContinuousClock.now + .seconds(15)
        while coordinator.isScanning || coordinator.lastScanTime == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func camera() throws -> LocalDevice {
        try #require(try context.fetch(FetchDescriptor<LocalDevice>()).first { $0.ipAddress == CameraPhase.ip })
    }
}

/// A later phase that rewrites every device's latency, as `ICMPLatencyPhase` does after the port scan.
private struct LatencyPhase: ScanPhase, Sendable {
    let id: ScanPhaseID = "securityFixtureLatency"
    let displayName = "Latency fixture"
    let weight: Double = 1.0

    func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
        // Only devices that answered, as ICMP only measures those.
        let unanswered = await accumulator.unconfirmedDeviceIPs()
        for ip in await accumulator.allDeviceIPs() where !unanswered.contains(ip) {
            await accumulator.setLatency(ip: ip, value: 2, source: .icmp)
        }
        await onProgress(1.0)
    }
}

/// Finds the camera, as the ARP phase would (or, when `found` is false, only another device so the
/// scan still applies). `cached`: the camera is only in the ARP cache and gave no answer.
private struct CameraPhase: ScanPhase, Sendable {
    static let ip = "192.0.2.23"
    static let mac = "AA:BB:CC:DD:EE:23"
    var found = true
    var cached = false
    let id: ScanPhaseID = "securityFixture"
    let displayName = "Security fixture"
    let weight: Double = 1.0

    func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
        if found {
            await accumulator.upsert(DiscoveredDevice(
                ipAddress: Self.ip, hostname: "camera.local", vendor: nil, macAddress: Self.mac,
                latency: cached ? nil : 3, discoveredAt: Date(), source: .local
            ), confirmsPresence: !cached)
        }
        if !found || cached {
            // Something must answer, or the reconciler skips the scan.
            await accumulator.upsert(DiscoveredDevice(
                ipAddress: "192.0.2.99", hostname: "other.local", vendor: nil, macAddress: "AA:BB:CC:DD:EE:99",
                latency: 3, discoveredAt: Date(), source: .local
            ))
        }
        await onProgress(1.0)
    }
}
