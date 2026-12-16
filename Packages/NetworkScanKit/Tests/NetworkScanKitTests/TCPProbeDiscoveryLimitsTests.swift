import Foundation
@testable import NetworkScanKit
import Testing

/// What discovery may use and what it must leave the latency pass (#728, review round 6):
/// a slow device keeps its timeout, hosts stop being scheduled at the deadline, every
/// connect holds a connection slot, and progress reaches 100% only at the end.
@Suite("TCPProbeScanPhase discovery limits (#728)")
struct TCPProbeDiscoveryLimitsTests {
    // MARK: - A slow device keeps its timeout

    @Test("a listed device that answers in 300 ms keeps its latency when 30 fast ones follow it")
    func slowListedDeviceKeepsItsLatency() async {
        // One device at a time. The 30 answers in 5 ms bring the shared timeout down to its
        // 100 ms floor; the slow device's own answer must still set its timeout.
        let phase = TCPProbeScanPhase(maxConcurrentHosts: 1, budget: Self.fixedBudget(), timedConnect: Self.answering(slow: "10.1.0.1"))
        let accumulator = ScanAccumulator()
        let listed = (1...31).map { "10.1.0.\($0)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

        let slow = await accumulator.snapshot().first { $0.ipAddress == "10.1.0.1" }
        #expect(slow?.latency == 300)
    }

    @Test("an unlisted host that answers in 300 ms keeps its latency when 30 fast ones follow it")
    func slowUnknownHostKeepsItsLatency() async {
        let phase = TCPProbeScanPhase(maxConcurrentHosts: 1, budget: Self.fixedBudget(), timedConnect: Self.answering(slow: "10.0.0.1"))
        let accumulator = ScanAccumulator()
        let unlisted = (1...31).map { "10.0.0.\($0)" }

        await phase.execute(context: Self.context(hosts: unlisted), accumulator: accumulator) { _ in }

        let devices = await accumulator.snapshot()
        #expect(devices.count == 31)
        #expect(devices.first { $0.ipAddress == "10.0.0.1" }?.latency == 300)
    }

    @Test("a host found in 700 ms on a secondary port, inside that port's 800 ms timeout, gets a latency")
    func hostFoundOnASlowSecondaryPortIsMeasured() async {
        // Port 8080 is tried with an 800 ms timeout; the latency pass starts from 500 ms.
        let phase = TCPProbeScanPhase(budget: Self.fixedBudget()) { _, port, timeout, _ in
            guard port == 8080, timeout >= .milliseconds(700) else {
                try? await Task.sleep(for: min(timeout, .milliseconds(20)))
                return nil
            }
            try? await Task.sleep(for: .milliseconds(700))
            return 700
        }
        let accumulator = ScanAccumulator()

        await phase.execute(context: Self.context(hosts: ["10.0.0.1"]), accumulator: accumulator) { _ in }

        #expect(await accumulator.snapshot().first?.latency == 700)
    }

    // MARK: - Hosts stop being scheduled at the deadline

    @Test("run by the scan engine with a slow progress callback, 20,000 hosts past the discovery deadline don't cost the found device its latency")
    func hostsPastTheDeadlineAreNotScheduled() async {
        // The first host answers at once; the other 20,000 never do. Each progress report
        // takes 1 ms, as a callback that crosses to the main actor can. Reporting on every
        // host left after the 0.3 s deadline would take 20 s of a 6 s phase.
        let asked = ConnectLog()
        let phase = TCPProbeScanPhase(
            timing: .init(phase: .seconds(6), discovery: .milliseconds(300)),
            budget: Self.fixedBudget()
        ) { ip, port, _, _ in
            await asked.record(ip)
            if ip == "10.0.0.1" { return port == 80 ? 5 : nil }
            try? await Task.sleep(for: .milliseconds(20))
            return nil
        }
        let hosts = (0...20000).map { "10.0.\($0 / 250).\($0 % 250 + 1)" }
        let engine = ScanEngine()
        let pipeline = ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])

        let devices = await engine.scan(pipeline: pipeline, context: Self.context(hosts: hosts)) { _, _ in
            try? await Task.sleep(for: .milliseconds(1))
        }

        #expect(devices.first { $0.ipAddress == "10.0.0.1" }?.latency == 5)
        #expect(await asked.addresses.count < 10000)
    }

    @Test("a cancelled scan gives back every connection slot")
    func cancelledScanReleasesItsSlots() async {
        let budget = Self.fixedBudget(15)
        let phase = TCPProbeScanPhase(maxConcurrentHosts: 10, budget: budget) { _, _, timeout, _ in
            try? await Task.sleep(for: timeout)
            return nil
        }
        let accumulator = ScanAccumulator()
        let listed = (1...50).map { "10.1.0.\($0)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }
        let unlisted = (1...200).map { "10.0.0.\($0)" }

        let scan = Task {
            await phase.execute(context: Self.context(hosts: unlisted + listed), accumulator: accumulator) { _ in }
        }
        try? await Task.sleep(for: .milliseconds(150))
        scan.cancel()
        await scan.value

        #expect(await budget.activeCount == 0)
        #expect(await budget.waitingCount == 0)
    }

    // MARK: - Every connect holds a connection slot

    @Test("asking listed devices for a port never has more connects in flight than connection slots", arguments: [60, 15])
    func listedSweepStaysInsideTheBudget(slots: Int) async {
        // 60 slots and 40 hosts at a time, or 15 and 10 as under critical thermal pressure.
        // Each listed device is tried on four ports.
        let load = ConnectLog()
        let phase = TCPProbeScanPhase(maxConcurrentHosts: slots == 60 ? 40 : 10, budget: Self.fixedBudget(slots)) { ip, _, _, _ in
            await load.begin(ip)
            try? await Task.sleep(for: .milliseconds(30))
            await load.end()
            return nil
        }
        let accumulator = ScanAccumulator()
        let listed = (1...120).map { "10.1.0.\($0)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

        #expect(await load.peakInFlight <= slots)
        #expect(await load.addresses.count == 120)
    }

    @Test("while listed devices are asked, something else waiting for a connection slot gets one before they are done")
    func anotherWaiterGetsASlotDuringTheListedSweep() async {
        let budget = Self.fixedBudget(15)
        let load = ConnectLog()
        let phase = TCPProbeScanPhase(maxConcurrentHosts: 10, budget: budget) { ip, _, _, _ in
            await load.begin(ip)
            try? await Task.sleep(for: .milliseconds(30))
            await load.end()
            return nil
        }
        let accumulator = ScanAccumulator()
        let listed = (1...200).map { "10.1.0.\($0)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        let other = Task { () -> Int in
            try? await Task.sleep(for: .milliseconds(100))
            await budget.acquire()
            let askedSoFar = await load.addresses.count
            await budget.release()
            return askedSoFar
        }
        await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

        #expect(await other.value < 200)
    }

    // MARK: - Progress

    @Test("progress never goes back and reaches 100% only after the last connect")
    func progressReachesOneOnlyAtTheEnd() async {
        // 20 unlisted hosts (two answer), 20 listed devices (all answer): all three steps run.
        let log = ConnectLog()
        let phase = TCPProbeScanPhase(budget: Self.fixedBudget()) { ip, port, _, _ in
            await log.record(ip)
            try? await Task.sleep(for: .milliseconds(5))
            let answers = ip.hasPrefix("10.1.") || ip == "10.0.0.3" || ip == "10.0.0.7"
            return answers && port == 80 ? 5 : nil
        }
        let accumulator = ScanAccumulator()
        let listed = (1...20).map { "10.1.0.\($0)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }
        let unlisted = (1...20).map { "10.0.0.\($0)" }

        await phase.execute(context: Self.context(hosts: unlisted + listed), accumulator: accumulator) { progress in
            await log.report(progress)
        }

        let reports = await log.progress
        #expect(reports.map(\.value) == reports.map(\.value).sorted())
        #expect(reports.last?.value == 1)
        // No report of 100% while connects were still to come.
        let connects = await log.connectCount
        #expect(reports.filter { $0.value >= 1 }.allSatisfy { $0.connectsBefore == connects })
        // The steps after the probing report too.
        #expect(reports.contains { $0.value > 0.5 && $0.value < 1 })
    }

    // MARK: - Helpers

    /// A network where `slow` answers port 80 in 300 ms and every other host in 5 ms; other
    /// ports refuse nothing and time out. A connect gives up at its timeout, as a real one does.
    private static func answering(slow: String) -> TCPProbeScanPhase.TimedConnect {
        { ip, port, timeout, _ in
            let answersIn: Duration = ip == slow ? .milliseconds(300) : .milliseconds(5)
            guard port == 80, answersIn <= timeout else {
                try? await Task.sleep(for: port == 80 ? timeout : min(timeout, .milliseconds(5)))
                return nil
            }
            try? await Task.sleep(for: answersIn)
            return ip == slow ? 300 : 5
        }
    }

    /// Connection slots that thermal pressure on the test host doesn't reduce.
    private static func fixedBudget(_ slots: Int = 60) -> ConnectionBudget {
        ConnectionBudget(limit: slots, appliesThermalLimit: false)
    }

    /// A device an earlier phase listed without a latency.
    private static func knownDevice(_ ip: String) -> DiscoveredDevice {
        DiscoveredDevice(ipAddress: ip, hostname: nil, vendor: nil, macAddress: nil, latency: nil, discoveredAt: Date(), source: .local)
    }

    private static func context(hosts: [String]) -> ScanContext {
        ScanContext(hosts: hosts, subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: nil)
    }
}

/// What the fake network saw: which addresses were connected to, how many connects were in
/// flight at once, and each progress report with the number of connects before it.
private actor ConnectLog {
    private(set) var addresses: Set<String> = []
    private(set) var connectCount = 0
    private(set) var peakInFlight = 0
    private(set) var progress: [(value: Double, connectsBefore: Int)] = []
    private var inFlight = 0

    func record(_ ip: String) {
        addresses.insert(ip)
        connectCount += 1
    }

    func begin(_ ip: String) {
        record(ip)
        inFlight += 1
        peakInFlight = max(peakInFlight, inFlight)
    }

    func end() {
        inFlight -= 1
    }

    func report(_ value: Double) {
        progress.append((value, connectCount))
    }
}
