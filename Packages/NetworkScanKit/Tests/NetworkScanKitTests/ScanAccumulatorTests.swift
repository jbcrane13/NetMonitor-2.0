import Testing
import Foundation
@testable import NetworkScanKit

struct ScanAccumulatorTests {

    private func makeDevice(
        ip: String,
        hostname: String? = nil,
        vendor: String? = nil,
        macAddress: String? = nil,
        latency: Double? = nil,
        source: DeviceSource = .local
    ) -> DiscoveredDevice {
        DiscoveredDevice(
            ipAddress: ip,
            hostname: hostname,
            vendor: vendor,
            macAddress: macAddress,
            latency: latency,
            discoveredAt: Date(),
            source: source
        )
    }

    @Test("starts empty")
    func startsEmpty() async {
        let acc = ScanAccumulator()
        #expect(await acc.isEmpty)
        #expect(await acc.snapshot().isEmpty)
    }

    @Test("upsert adds new device")
    func upsertAddsDevice() async {
        let acc = ScanAccumulator()
        let device = makeDevice(ip: "192.168.1.1")
        await acc.upsert(device)
        #expect(await acc.count == 1)
        #expect(await acc.contains(ip: "192.168.1.1"))
    }

    @Test("upsert multiple unique devices")
    func upsertMultipleUnique() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "192.168.1.1"))
        await acc.upsert(makeDevice(ip: "192.168.1.2"))
        await acc.upsert(makeDevice(ip: "192.168.1.3"))
        #expect(await acc.count == 3)
    }

    @Test("upsert with same IP merges - existing fields win")
    func upsertMergesExistingFieldsWin() async {
        let acc = ScanAccumulator()
        let first = makeDevice(ip: "192.168.1.1", hostname: "original.local", vendor: "VendorA", latency: 5.0)
        let second = makeDevice(ip: "192.168.1.1", hostname: "override.local", vendor: "VendorB", latency: 10.0)
        await acc.upsert(first)
        await acc.upsert(second)
        #expect(await acc.count == 1)
        let devices = await acc.snapshot()
        let merged = devices[0]
        // existing fields take priority
        #expect(merged.hostname == "original.local")
        #expect(merged.vendor == "VendorA")
        #expect(merged.latency == 5.0)
    }

    @Test("upsert fills in nil fields from incoming")
    func upsertFillsNilFromIncoming() async {
        let acc = ScanAccumulator()
        let first = makeDevice(ip: "192.168.1.1", hostname: nil, vendor: nil)
        let second = makeDevice(ip: "192.168.1.1", hostname: "filled.local", vendor: "Apple")
        await acc.upsert(first)
        await acc.upsert(second)
        let devices = await acc.snapshot()
        #expect(devices[0].hostname == "filled.local")
        #expect(devices[0].vendor == "Apple")
    }

    @Test("contains returns false for unknown IP")
    func containsReturnsFalse() async {
        let acc = ScanAccumulator()
        #expect(await acc.contains(ip: "10.0.0.99") == false)
    }

    @Test("contains returns true after insert")
    func containsReturnsTrueAfterInsert() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "10.0.0.1"))
        #expect(await acc.contains(ip: "10.0.0.1") == true)
    }

    @Test("knownIPs returns all inserted IPs")
    func knownIPsReturnsAll() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "192.168.1.1"))
        await acc.upsert(makeDevice(ip: "192.168.1.2"))
        let ips = await acc.knownIPs()
        #expect(ips == Set(["192.168.1.1", "192.168.1.2"]))
    }

    @Test("ipsWithoutLatency returns IPs missing latency")
    func ipsWithoutLatency() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "192.168.1.1", latency: 5.0))  // has latency
        await acc.upsert(makeDevice(ip: "192.168.1.2", latency: nil))   // no latency
        await acc.upsert(makeDevice(ip: "192.168.1.3", latency: nil))   // no latency
        let missing = await acc.ipsWithoutLatency()
        #expect(missing.count == 2)
        #expect(missing.contains("192.168.1.2"))
        #expect(missing.contains("192.168.1.3"))
    }

    @Test("allDeviceIPs returns all IPs")
    func allDeviceIPs() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "10.0.0.1"))
        await acc.upsert(makeDevice(ip: "10.0.0.2"))
        let all = await acc.allDeviceIPs()
        #expect(all.count == 2)
        #expect(all.contains("10.0.0.1"))
        #expect(all.contains("10.0.0.2"))
    }

    @Test("setLatency sets latency when nil")
    func setLatencySetsWhenNil() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "192.168.1.1", latency: nil))
        await acc.setLatency(ip: "192.168.1.1", value: 42.0, source: .tcpHandshake)
        let devices = await acc.snapshot()
        #expect(devices[0].latency == 42.0)
    }

    @Test("setLatency is no-op for unknown IP")
    func setLatencyUnknownIP() async {
        let acc = ScanAccumulator()
        await acc.setLatency(ip: "10.0.0.99", value: 5.0, source: .icmp)  // should not crash
        #expect(await acc.isEmpty)
    }

    @Test("setLatency: higher-ranked source overwrites lower-ranked")
    func setLatencyHigherRankOverwrites() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "192.168.1.1", latency: nil))
        await acc.setLatency(ip: "192.168.1.1", value: 10.0, source: .tcpHandshake)
        await acc.setLatency(ip: "192.168.1.1", value: 2.0, source: .icmp)
        let devices = await acc.snapshot()
        #expect(devices[0].latency == 2.0)
    }

    @Test("setLatency: equal-ranked source does not overwrite")
    func setLatencyEqualRankDoesNotOverwrite() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "192.168.1.1", latency: nil))
        await acc.setLatency(ip: "192.168.1.1", value: 10.0, source: .tcpHandshake)
        await acc.setLatency(ip: "192.168.1.1", value: 99.0, source: .tcpHandshake)
        let devices = await acc.snapshot()
        #expect(devices[0].latency == 10.0)
    }

    @Test("setLatency: lower-ranked source does not overwrite higher-ranked")
    func setLatencyLowerRankDoesNotOverwrite() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "192.168.1.1", latency: nil))
        await acc.setLatency(ip: "192.168.1.1", value: 2.0, source: .icmp)
        await acc.setLatency(ip: "192.168.1.1", value: 999.0, source: .tcpHandshake)
        let devices = await acc.snapshot()
        #expect(devices[0].latency == 2.0)
    }

    @Test("setLatency: a latency set via upsert (untracked source) is treated as tcpHandshake")
    func setLatencyUntrackedSourceTreatedAsTCPHandshake() async {
        let acc = ScanAccumulator()
        // upsert carries a latency directly (as TCPProbeScanPhase.probeHost does);
        // no setLatency call has recorded a source for it yet.
        await acc.upsert(makeDevice(ip: "192.168.1.1", latency: 50.0))

        // A further tcpHandshake write must not overwrite (equal rank).
        await acc.setLatency(ip: "192.168.1.1", value: 999.0, source: .tcpHandshake)
        #expect(await acc.snapshot()[0].latency == 50.0)

        // icmp outranks the implicit tcpHandshake and must overwrite.
        await acc.setLatency(ip: "192.168.1.1", value: 3.0, source: .icmp)
        #expect(await acc.snapshot()[0].latency == 3.0)
    }

    @Test("ipsNeedingLatency(below:) includes entries with no latency")
    func ipsNeedingLatencyIncludesNoLatency() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "192.168.1.1", latency: nil))
        let ips = await acc.ipsNeedingLatency(below: .icmp)
        #expect(ips.contains("192.168.1.1"))
    }

    @Test("ipsNeedingLatency(below:) excludes entries at or above the threshold")
    func ipsNeedingLatencyExcludesAtOrAboveThreshold() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "192.168.1.1", latency: nil))
        await acc.setLatency(ip: "192.168.1.1", value: 3.0, source: .icmp)
        let ips = await acc.ipsNeedingLatency(below: .icmp)
        #expect(!ips.contains("192.168.1.1"))
    }

    @Test("ipsNeedingLatency(below:) includes entries below the threshold")
    func ipsNeedingLatencyIncludesBelowThreshold() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "192.168.1.1", latency: nil))
        await acc.setLatency(ip: "192.168.1.1", value: 30.0, source: .tcpHandshake)
        let ips = await acc.ipsNeedingLatency(below: .icmp)
        #expect(ips.contains("192.168.1.1"))
    }

    @Test("ipsNeedingLatency(below:) treats an untracked-source latency (set via upsert) as tcpHandshake")
    func ipsNeedingLatencyUntrackedSourceTreatedAsTCPHandshake() async {
        let acc = ScanAccumulator()
        // No setLatency call has run for this IP; the latency came straight
        // from upsert (as TCPProbeScanPhase.probeHost's discovery does).
        await acc.upsert(makeDevice(ip: "192.168.1.1", latency: 50.0))

        // Below icmp: the implicit tcpHandshake rank is below icmp, so it qualifies.
        let belowICMP = await acc.ipsNeedingLatency(below: .icmp)
        #expect(belowICMP.contains("192.168.1.1"))

        // Below tcpHandshake: nothing ranks below the floor, so it does not qualify.
        let belowTCPHandshake = await acc.ipsNeedingLatency(below: .tcpHandshake)
        #expect(!belowTCPHandshake.contains("192.168.1.1"))
    }

    @Test("sortedSnapshot returns devices in numeric IP order")
    func sortedSnapshotNumericOrder() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "10.0.0.10"))
        await acc.upsert(makeDevice(ip: "10.0.0.9"))
        await acc.upsert(makeDevice(ip: "10.0.0.100"))
        let sorted = await acc.sortedSnapshot()
        #expect(sorted[0].ipAddress == "10.0.0.9")
        #expect(sorted[1].ipAddress == "10.0.0.10")
        #expect(sorted[2].ipAddress == "10.0.0.100")
    }

    @Test("reset clears all state")
    func resetClearsAll() async {
        let acc = ScanAccumulator()
        await acc.upsert(makeDevice(ip: "192.168.1.1"))
        await acc.upsert(makeDevice(ip: "192.168.1.2"))
        #expect(await acc.count == 2)
        await acc.reset()
        #expect(await acc.isEmpty)
        #expect(await acc.snapshot().isEmpty)
        #expect(await acc.knownIPs().isEmpty)
        #expect(await acc.contains(ip: "192.168.1.1") == false)
    }
}

@Suite("ScanAccumulator lowerLatency (#728)")
struct ScanAccumulatorLowerLatencyTests {
    private static func device(_ ip: String, latency: Double? = nil) -> DiscoveredDevice {
        DiscoveredDevice(ipAddress: ip, hostname: nil, vendor: nil, macAddress: nil, latency: latency, discoveredAt: Date(), source: .local)
    }

    @Test("a lower reading from the same source replaces the published one; a higher one doesn't")
    func lowersOnlyToABetterReading() async {
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.device("10.0.0.1"))
        await accumulator.setLatency(ip: "10.0.0.1", value: 9, source: .tcpHandshake)

        await accumulator.lowerLatency(ip: "10.0.0.1", to: 12, source: .tcpHandshake)
        #expect(await accumulator.snapshot().first?.latency == 9)
        await accumulator.lowerLatency(ip: "10.0.0.1", to: 5, source: .tcpHandshake)
        #expect(await accumulator.snapshot().first?.latency == 5)
    }

    @Test("a latency the device was listed with, with no source recorded, counts as a TCP handshake")
    func lowersAnUntrackedLatency() async {
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.device("10.0.0.1", latency: 9))

        await accumulator.lowerLatency(ip: "10.0.0.1", to: 5, source: .tcpHandshake)

        #expect(await accumulator.snapshot().first?.latency == 5)
    }

    @Test("a reading from another source, or for a device with no latency, changes nothing")
    func leavesOtherSourcesAlone() async {
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.device("10.0.0.1"))
        await accumulator.upsert(Self.device("10.0.0.2"))
        await accumulator.setLatency(ip: "10.0.0.1", value: 9, source: .icmp)

        await accumulator.lowerLatency(ip: "10.0.0.1", to: 5, source: .tcpHandshake)
        await accumulator.lowerLatency(ip: "10.0.0.2", to: 5, source: .tcpHandshake)

        let devices = await accumulator.snapshot()
        #expect(devices.first { $0.ipAddress == "10.0.0.1" }?.latency == 9)
        #expect(devices.first { $0.ipAddress == "10.0.0.2" }?.latency == nil)
    }

    @Test("a reading that arrives from a cancelled scan changes nothing")
    func ignoresACancelledScan() async {
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.device("10.0.0.1"))
        await accumulator.setLatency(ip: "10.0.0.1", value: 9, source: .tcpHandshake)

        let scan = Task {
            // Ends at once when the task is cancelled.
            try? await Task.sleep(for: .seconds(600))
            await accumulator.lowerLatency(ip: "10.0.0.1", to: 5, source: .tcpHandshake)
        }
        scan.cancel()
        await scan.value

        #expect(await accumulator.snapshot().first?.latency == 9)
    }
}
