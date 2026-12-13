import Testing
import Foundation
import Network
@testable import NetworkScanKit

/// The TCP latency a device keeps is read in a low-load pass after discovery (#728).
/// Fakes stand in for the timed connect; the one real probe goes to 127.0.0.1 only.
@Suite("TCPProbeScanPhase latency pass (#728)")
struct TCPProbeLatencyPassTests {

    @Test("a device's latency is read with at most 4 connects in flight")
    func latencyIsReadAtLowLoad() async {
        // A connect on this network takes as many ms as there are connects in flight.
        let network = LoadedNetwork()
        let phase = TCPProbeScanPhase { _, _, _, _ in
            await network.connect()
        }
        let ips = (1...20).map { "192.168.1.\($0)" }
        let accumulator = ScanAccumulator()
        for ip in ips {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: ips), accumulator: accumulator) { _ in }

        let latencies = await accumulator.snapshot().map(\.latency)
        #expect(latencies.count == 20)
        #expect(latencies.allSatisfy { $0 != nil })
        #expect(latencies.compactMap(\.self).max() ?? .infinity <= 4)
    }

    @Test("a device keeps the lowest of three readings, and the reading that found its port is not one of them")
    func keepsLowestOfThreeReadings() async {
        // Only 443 answers. Its first answer (1 ms) is the one that finds the port.
        let readings = ScriptedReadings([1, 9, 5, 7])
        let phase = TCPProbeScanPhase { _, port, _, _ in
            port == 443 ? await readings.next() : nil
        }
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("192.168.1.1"), confirmsPresence: false)

        await phase.execute(context: Self.context(hosts: ["192.168.1.1"]), accumulator: accumulator) { _ in }

        let device = await accumulator.snapshot().first
        #expect(device?.latency == 5)
        #expect(device?.isCached == false)
    }

    @Test("a device whose port answers once and then goes quiet is present, with no latency")
    func portThatStopsAnsweringLeavesNoLatency() async {
        // 443 answers the connect that finds it, then nothing.
        let readings = ScriptedReadings([1])
        let phase = TCPProbeScanPhase { _, port, _, _ in
            port == 443 ? await readings.next() : nil
        }
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("192.168.1.1"), confirmsPresence: false)

        await phase.execute(context: Self.context(hosts: ["192.168.1.1"]), accumulator: accumulator) { _ in }

        let device = await accumulator.snapshot().first
        #expect(device?.latency == nil)
        #expect(device?.isCached == false)
    }

    @Test("a device the probe discovers gets its latency from the low-load pass, not from the discovery handshake")
    func discoveredDeviceIsMeasuredAfterDiscovery() async {
        // 127.0.0.1 answers the discovery ports (a handshake or a reset) on any Mac.
        let phase = TCPProbeScanPhase { _, _, _, _ in
            3
        }
        let accumulator = ScanAccumulator()

        await phase.execute(context: Self.context(hosts: ["127.0.0.1"]), accumulator: accumulator) { _ in }

        let device = await accumulator.snapshot().first
        #expect(device?.ipAddress == "127.0.0.1")
        #expect(device?.latency == 3)
    }

    /// A device an earlier phase listed without a latency.
    private static func knownDevice(_ ip: String) -> DiscoveredDevice {
        DiscoveredDevice(
            ipAddress: ip,
            hostname: nil,
            vendor: nil,
            macAddress: nil,
            latency: nil,
            discoveredAt: Date(),
            source: .local
        )
    }

    private static func context(hosts: [String]) -> ScanContext {
        ScanContext(hosts: hosts, subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: nil)
    }
}

// MARK: - Test helpers

/// A network where a connect takes as many milliseconds as there are connects in flight.
private actor LoadedNetwork {
    private var inFlight = 0

    func connect() async -> Double {
        inFlight += 1
        let reading = Double(inFlight)
        try? await Task.sleep(for: .milliseconds(5))
        inFlight -= 1
        return reading
    }
}

/// Hands out the given readings in order, then stops answering.
private actor ScriptedReadings {
    private var remaining: [Double]

    init(_ readings: [Double]) {
        remaining = readings
    }

    func next() -> Double? {
        remaining.isEmpty ? nil : remaining.removeFirst()
    }
}
