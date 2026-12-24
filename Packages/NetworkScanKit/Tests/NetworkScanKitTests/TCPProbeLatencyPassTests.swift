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
        let phase = TCPProbeScanPhase { ip, port, _, _ in
            await network.connect(ip: ip, port: port)
        }
        let ips = (1...20).map { "10.0.0.\($0)" }
        let accumulator = ScanAccumulator()
        for ip in ips {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: ips), accumulator: accumulator) { _ in }

        // Three readings for each of the 20 devices, on the port that found it.
        #expect(await network.repeatConnects == 60)
        #expect(await network.peakDuringRepeats <= 4)
        let latencies = await accumulator.snapshot().compactMap(\.latency)
        #expect(latencies.count == 20)
        #expect(latencies.max() ?? .infinity <= 4)
    }

    @Test("a caller that allows one host at a time gets one reading at a time")
    func passKeepsTheCallersHostLimit() async {
        let network = LoadedNetwork()
        let phase = TCPProbeScanPhase(maxConcurrentHosts: 1) { ip, port, _, _ in
            await network.connect(ip: ip, port: port)
        }
        let ips = (1...5).map { "10.0.0.\($0)" }
        let accumulator = ScanAccumulator()
        for ip in ips {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: ips), accumulator: accumulator) { _ in }

        #expect(await network.repeatConnects == 15)
        #expect(await network.peakDuringRepeats == 1)
    }

    @Test("the lowest of three readings replaces the figure the device was found with")
    func keepsLowestOfThreeReadings() async {
        // Only 443 answers. Its first answer (40 ms) finds the device; a fourth reading would be 1 ms.
        let readings = ScriptedReadings([40, 9, 5, 7, 1])
        let phase = TCPProbeScanPhase { _, port, _, _ in
            port == 443 ? await readings.next() : nil
        }
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.0.0.1"), confirmsPresence: false)

        await phase.execute(context: Self.context(hosts: ["10.0.0.1"]), accumulator: accumulator) { _ in }

        let device = await accumulator.snapshot().first
        #expect(device?.latency == 5)
        #expect(device?.isCached == false)
    }

    @Test("a device whose port answers once and then goes quiet keeps the figure it was found with")
    func portThatStopsAnsweringKeepsTheDiscoveryFigure() async {
        // 443 answers the connect that finds it, then nothing.
        let readings = ScriptedReadings([40])
        let phase = TCPProbeScanPhase { _, port, _, _ in
            port == 443 ? await readings.next() : nil
        }
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.0.0.1"), confirmsPresence: false)

        await phase.execute(context: Self.context(hosts: ["10.0.0.1"]), accumulator: accumulator) { _ in }

        let device = await accumulator.snapshot().first
        #expect(device?.latency == 40)
        #expect(device?.isCached == false)
    }

    @Test("a device the pass has no time for keeps the figure it was found with")
    func unreachedDeviceKeepsTheDiscoveryFigure() async {
        // Any reading after the one that finds the device would be 5 ms.
        let readings = ScriptedReadings([40, 5, 5, 5])
        let phase = TCPProbeScanPhase(latencyPassBudget: .zero) { _, port, _, _ in
            port == 443 ? await readings.next() : nil
        }
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.0.0.1"), confirmsPresence: false)

        await phase.execute(context: Self.context(hosts: ["10.0.0.1"]), accumulator: accumulator) { _ in }

        let device = await accumulator.snapshot().first
        #expect(device?.latency == 40)
        #expect(device?.isCached == false)
        #expect(await readings.left == 3)
    }

    @Test("when the scan ends during the pass, the device keeps the figure it was found with")
    func passCutShortKeepsTheDiscoveryFigure() async {
        // 443 answers the connect that finds the device in 40 ms. The next connect, the pass's
        // first, ends only when the scan is cancelled, with a reading of 1 ms.
        let readings = ScriptedReadings([40])
        let passStarted = Flag()
        let phase = TCPProbeScanPhase(latencyPassBudget: .seconds(600)) { _, port, _, _ in
            guard port == 443 else { return nil }
            if let reading = await readings.next() { return reading }
            await passStarted.set()
            try? await Task.sleep(for: .seconds(600))
            return 1
        }
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.0.0.1"), confirmsPresence: false)

        let scan = Task {
            await phase.execute(context: Self.context(hosts: ["10.0.0.1"]), accumulator: accumulator) { _ in }
        }
        let sampled = await eventually { await passStarted.isSet }
        scan.cancel()
        await scan.value

        #expect(sampled, "the pass never took a reading")
        let device = await accumulator.snapshot().first
        #expect(device?.latency == 40)
        #expect(device?.isCached == false)
    }

    @Test("when every connection slot is taken past the pass's cutoff, the phase ends without waiting for one")
    func passStopsWaitingForSlotsAtItsCutoff() async {
        // One slot in all. While the last of the six devices is being found, another task lines
        // up for the slot, so it has it before the pass asks and keeps it to the end.
        let budget = ConnectionBudget(limit: 1)
        let found = Counter()
        let holder = SlotHolder(budget: budget)
        let phase = TCPProbeScanPhase(latencyPassBudget: .milliseconds(200), budget: budget) { _, port, _, _ in
            guard port == 443 else { return nil }
            let count = await found.increment()
            if count == 6 { await holder.lineUp() }
            return count <= 6 ? 40 : 1
        }
        let ips = (1...6).map { "10.0.0.\($0)" }
        let accumulator = ScanAccumulator()
        for ip in ips {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        let ended = Flag()
        let scan = Task {
            await phase.execute(context: Self.context(hosts: ips), accumulator: accumulator) { _ in }
            await ended.set()
        }
        let endedInTime = await eventually { await ended.isSet }
        let slotStillHeld = await holder.isHolding
        scan.cancel()
        await holder.letGo()
        await scan.value

        #expect(endedInTime, "the phase kept waiting for a connection slot")
        #expect(slotStillHeld)
        #expect(await found.value == 6)
        #expect(await accumulator.snapshot().map(\.latency) == Array(repeating: 40, count: 6))
    }

    @Test("a device keeps the readings taken before the cutoff when the last one is cut off")
    func readingsBeforeTheCutoffCount() async {
        // Found at 40 ms, read at 5 ms, then a reading that ends only when it is cancelled.
        let readings = ScriptedReadings([40, 5])
        let phase = TCPProbeScanPhase(latencyPassBudget: .seconds(1)) { _, port, _, _ in
            guard port == 443 else { return nil }
            if let reading = await readings.next() { return reading }
            try? await Task.sleep(for: .seconds(600))
            return nil
        }
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.0.0.1"), confirmsPresence: false)

        let ended = Flag()
        let scan = Task {
            await phase.execute(context: Self.context(hosts: ["10.0.0.1"]), accumulator: accumulator) { _ in }
            await ended.set()
        }
        let endedInTime = await eventually { await ended.isSet }
        scan.cancel()
        await scan.value

        #expect(endedInTime, "the phase waited for a reading past the cutoff")
        #expect(await accumulator.snapshot().first?.latency == 5)
    }

    @Test("progress stays below 1 until the pass is over")
    func progressCoversThePass() async {
        // 127.0.0.1 goes through the probe loop, the other four are listed devices.
        let progress = ProgressLog()
        let answered = AnsweredAddresses()
        let phase = TCPProbeScanPhase { ip, port, _, _ in
            guard port == 443 || ip == "127.0.0.1" else { return nil }
            if await answered.isRepeat(ip) || ip == "127.0.0.1" { await progress.markReading() }
            return 1
        }
        let listed = (1...4).map { "10.0.0.\($0)" }
        let accumulator = ScanAccumulator()
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: listed + ["127.0.0.1"]), accumulator: accumulator) { value in
            await progress.append(value)
        }

        let values = await progress.values
        #expect(values.first == 0)
        #expect(values.last == 1)
        #expect(values.filter { $0 >= 1 }.count == 1)
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 < $1 })
        // The bar moves while the pass runs, not only before and after it.
        #expect(await Set(progress.valuesDuringReadings).count > 1)
    }

    @Test("a listed device is still asked on its four ports at once, on one connection slot")
    func listedDeviceIsAskedOnFourPortsOnOneSlot() async {
        // With one slot in the whole budget, a slot per connect would never have four in flight.
        let ports = PortMeetingPoint(expected: 4)
        let phase = TCPProbeScanPhase(budget: ConnectionBudget(limit: 1)) { _, port, _, _ in
            await ports.arrive(port)
            return nil
        }
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.0.0.1"), confirmsPresence: false)

        await phase.execute(context: Self.context(hosts: ["10.0.0.1"]), accumulator: accumulator) { _ in }

        #expect(await ports.peak == 4)
        let asked = await ports.asked.sorted()
        #expect(asked.count == 4)
        #expect(asked.prefix(3) == [22, 80, 443])
        #expect((33_000...44_000).contains(asked.last ?? 0))
        let device = await accumulator.snapshot().first
        #expect(device?.latency == nil)
        #expect(device?.isCached == true)
    }

    @Test("listed devices' timeouts still shrink to what the network has shown")
    func listedDeviceTimeoutsAdapt() async {
        // One at a time: three answers of 5 ms, then a device that never answers.
        let timeouts = TimeoutLog()
        let phase = TCPProbeScanPhase(maxConcurrentHosts: 1) { ip, port, timeout, _ in
            await timeouts.record(timeout, for: ip)
            return port == 443 && ip != "10.0.0.4" ? 5 : nil
        }
        let accumulator = ScanAccumulator()
        for host in 1...4 {
            await accumulator.upsert(Self.knownDevice("10.0.0.\(host)"), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: (1...4).map { "10.0.0.\($0)" }), accumulator: accumulator) { _ in }

        #expect(await timeouts.first["10.0.0.1"] == .milliseconds(500))
        #expect(await timeouts.first["10.0.0.4"] == .milliseconds(100))
    }

    @Test("a device the probe discovers has its discovery figure lowered by the pass")
    func discoveredDeviceIsReadAgain() async {
        // 127.0.0.1 answers the discovery ports (a handshake or a reset) on any Mac, in far
        // more than the nanosecond the fake reads.
        let phase = TCPProbeScanPhase { _, _, _, _ in
            0.000_001
        }
        let accumulator = ScanAccumulator()

        await phase.execute(context: Self.context(hosts: ["127.0.0.1"]), accumulator: accumulator) { _ in }

        let device = await accumulator.snapshot().first
        #expect(device?.ipAddress == "127.0.0.1")
        #expect(device?.latency == 0.000_001)
    }

    @Test("a device the probe discovers keeps its discovery figure when the pass gets no reading")
    func discoveredDeviceKeepsTheDiscoveryFigure() async {
        let phase = TCPProbeScanPhase { _, _, _, _ in nil }
        let accumulator = ScanAccumulator()

        await phase.execute(context: Self.context(hosts: ["127.0.0.1"]), accumulator: accumulator) { _ in }

        let device = await accumulator.snapshot().first
        #expect(device?.ipAddress == "127.0.0.1")
        #expect(device?.latency != nil)
    }

    @Test("the phase sets no timeout of its own, so the engine's 30 s still ends it")
    func phaseKeepsTheEngineTimeout() {
        #expect(TCPProbeScanPhase().timeout == nil)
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

/// Polls `condition` until it holds, for 10 s at most, and returns whether it did.
private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

private actor Flag {
    private(set) var isSet = false

    func set() { isSet = true }
}

private actor Counter {
    private(set) var value = 0

    func increment() -> Int {
        value += 1
        return value
    }
}

/// Takes a connection slot and keeps it until told to let go.
private actor SlotHolder {
    private let budget: ConnectionBudget
    private var task: Task<Void, Never>?
    private(set) var isHolding = false

    init(budget: ConnectionBudget) {
        self.budget = budget
    }

    /// Returns once the holder is next in line for a slot.
    func lineUp() async {
        task = Task {
            _ = await withConnectionSlot(budget: budget) {
                await self.hold()
            }
        }
        _ = await eventually { await budget.waitingCount == 1 }
    }

    private func hold() async {
        isHolding = true
        try? await Task.sleep(for: .seconds(600))
        isHolding = false
    }

    func letGo() async {
        task?.cancel()
        await task?.value
    }
}

private actor AnsweredAddresses {
    private var seen: Set<String> = []

    /// Whether this address has answered before.
    func isRepeat(_ ip: String) -> Bool {
        !seen.insert(ip).inserted
    }
}

/// The progress values reported, and which of them was the latest at each pass reading.
private actor ProgressLog {
    private(set) var values: [Double] = []
    private(set) var valuesDuringReadings: [Double] = []

    func append(_ value: Double) { values.append(value) }

    func markReading() {
        if let last = values.last { valuesDuringReadings.append(last) }
    }
}

/// A network where only port 443 answers, in as many milliseconds as there are connects in
/// flight. A repeat connect is any to an address after 443 there has answered once: a reading
/// of the latency pass.
private actor LoadedNetwork {
    private var inFlight = 0
    private var answered: Set<String> = []
    private(set) var repeatConnects = 0
    private(set) var peakDuringRepeats = 0

    func connect(ip: String, port: UInt16) async -> Double? {
        inFlight += 1
        defer { inFlight -= 1 }
        let reading = Double(inFlight)
        if port == 443, !answered.insert(ip).inserted {
            repeatConnects += 1
            peakDuringRepeats = max(peakDuringRepeats, inFlight)
        }
        try? await Task.sleep(for: .milliseconds(5))
        return port == 443 ? reading : nil
    }
}

/// Holds each connect until the expected number are in flight together, for 2 s at most.
private actor PortMeetingPoint {
    private let expected: Int
    private var inFlight = 0
    private(set) var peak = 0
    private(set) var asked: [UInt16] = []

    init(expected: Int) {
        self.expected = expected
    }

    func arrive(_ port: UInt16) async {
        asked.append(port)
        inFlight += 1
        peak = max(peak, inFlight)
        for _ in 0..<400 where peak < expected {
            try? await Task.sleep(for: .milliseconds(5))
        }
        inFlight -= 1
    }
}

/// The timeout each address was first asked with.
private actor TimeoutLog {
    private(set) var first: [String: Duration] = [:]

    func record(_ timeout: Duration, for ip: String) {
        if first[ip] == nil { first[ip] = timeout }
    }
}

/// Hands out the given readings in order, then stops answering.
private actor ScriptedReadings {
    private var remaining: [Double]

    init(_ readings: [Double]) {
        remaining = readings
    }

    var left: Int { remaining.count }

    func next() -> Double? {
        remaining.isEmpty ? nil : remaining.removeFirst()
    }
}
