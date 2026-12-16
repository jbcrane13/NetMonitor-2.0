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
        #expect((latencies.compactMap(\.self).max() ?? .infinity) <= 4)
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

    @Test("run by the scan engine, every device that answers gets a latency even when the latency pass outlasts the engine's default deadline")
    func latencyPassIsNotCutByTheEngineDefaultDeadline() async {
        // 60 devices, 50 ms per connect: three readings each, 4 at a time, take over 2 s.
        let phase = TCPProbeScanPhase { _, _, _, _ in
            try? await Task.sleep(for: .milliseconds(50))
            return 50
        }
        let ips = (1...60).map { "192.168.1.\($0)" }
        let engine = ScanEngine(phaseTimeout: .seconds(1))
        for ip in ips {
            await engine.accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }
        let pipeline = ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])

        let started = ContinuousClock.now
        let devices = await engine.scan(pipeline: pipeline, context: Self.context(hosts: ips)) { _, _ in }
        let elapsed = ContinuousClock.now - started

        #expect(devices.count == 60)
        #expect(devices.filter { $0.latency == nil }.isEmpty)
        #expect(elapsed < .seconds(10))
    }

    @Test("once the refinement window has passed, each device gets one reading")
    func lateDevicesGetOneReading() async {
        // Only port 80 answers. The window is already over when the latency pass starts.
        let connects = ConnectCounter()
        let phase = TCPProbeScanPhase(timing: .init(latencyRefinement: .zero)) { ip, port, _, _ in
            guard port == 80 else { return nil }
            await connects.record(ip)
            return 20
        }
        let ips = (1...8).map { "192.168.1.\($0)" }
        let accumulator = ScanAccumulator()
        for ip in ips {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: ips), accumulator: accumulator) { _ in }

        #expect(await accumulator.snapshot().filter { $0.latency == nil }.isEmpty)
        // One connect finds the port and one reads the latency.
        for ip in ips {
            #expect(await connects.count(for: ip) == 2)
        }
    }

    @Test("run by the scan engine, a device found early keeps its latency when the rest of discovery is slow")
    func slowDiscoveryLeavesTimeForTheLatencyPass() async {
        // One host answers at once. The other 200 never answer, 2 hosts at a time (as under
        // thermal pressure), which would take minutes. Discovery has 0.3 s of a 10 s phase.
        let phase = TCPProbeScanPhase(
            maxConcurrentHosts: 2,
            timing: .init(phase: .seconds(10), discovery: .milliseconds(300))
        ) { ip, _, timeout, _ in
            if ip == "10.0.0.1" { return 5 }
            try? await Task.sleep(for: timeout)
            return nil
        }
        let hosts = ["10.0.0.1"] + (2...201).map { "10.0.0.\($0)" }
        let pipeline = ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])

        let started = ContinuousClock.now
        let devices = await ScanEngine().scan(pipeline: pipeline, context: Self.context(hosts: hosts)) { _, _ in }
        let elapsed = ContinuousClock.now - started

        #expect(devices.map(\.ipAddress) == ["10.0.0.1"])
        #expect(devices.first?.latency == 5)
        #expect(elapsed < .seconds(5))
    }

    @Test("run by the scan engine, a new device is found even when many listed devices never answer")
    func silentListedDevicesDoNotStarveDiscovery() async {
        // 100 listed devices never answer, 2 at a time (as under thermal pressure): asking
        // them all would take 25 s. One unlisted host answers at once.
        let phase = TCPProbeScanPhase(
            maxConcurrentHosts: 2,
            timing: .init(phase: .seconds(10), discovery: .milliseconds(500), listedDevicePorts: .milliseconds(300))
        ) { ip, _, timeout, _ in
            if ip == "10.0.9.9" { return 5 }
            try? await Task.sleep(for: timeout)
            return nil
        }
        let listed = (1...100).map { "10.0.0.\($0)" }
        let engine = ScanEngine()
        for ip in listed {
            await engine.accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }
        let pipeline = ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])

        let started = ContinuousClock.now
        let devices = await engine.scan(pipeline: pipeline, context: Self.context(hosts: listed + ["10.0.9.9"])) { _, _ in }
        let elapsed = ContinuousClock.now - started

        let found = devices.first { $0.ipAddress == "10.0.9.9" }
        #expect(found?.latency == 5)
        #expect(devices.count == 101)
        #expect(elapsed < .seconds(5))
    }

    @Test("after probing runs to its deadline, devices listed before it and during it are asked, and not while it runs")
    func listedDevicesHaveTheirOwnWindows() async throws {
        // 50 unlisted hosts never answer, 2 at a time, so probing runs to its 0.5 s deadline
        // and the listed devices are asked in the time they are given after it.
        // 10.0.8.8 was listed before the phase; another phase (SSDP, say) lists 10.0.9.9
        // while probing runs. Both answer on port 80 only.
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.0.8.8"), confirmsPresence: false)
        let connects = ConnectOrder()
        let phase = TCPProbeScanPhase(
            maxConcurrentHosts: 2,
            timing: .init(phase: .seconds(10), discovery: .milliseconds(500), listedDevicePorts: .seconds(2))
        ) { ip, port, timeout, _ in
            await connects.record(ip)
            if ip == "10.0.8.8" || ip == "10.0.9.9" { return port == 80 ? 4 : nil }
            await accumulator.upsert(Self.knownDevice("10.0.9.9"), confirmsPresence: false)
            try? await Task.sleep(for: timeout)
            return nil
        }
        let hosts = (1...50).map { "10.0.0.\($0)" }

        await phase.execute(context: Self.context(hosts: hosts), accumulator: accumulator) { _ in }

        let devices = await accumulator.snapshot()
        let listedBefore = devices.first { $0.ipAddress == "10.0.8.8" }
        let listedMeanwhile = devices.first { $0.ipAddress == "10.0.9.9" }
        #expect(listedBefore?.latency == 4)
        #expect(listedMeanwhile?.latency == 4)
        #expect(listedMeanwhile?.isCached == false)
        // Asked once the probing had finished, not beside it: no unlisted host was connected
        // to after the first listed device was.
        let order = await connects.order
        let firstAsked = try #require(order.firstIndex { $0 == "10.0.8.8" || $0 == "10.0.9.9" })
        #expect(!order[firstAsked...].contains { $0.hasPrefix("10.0.0.") })
    }

    @Test("a listed device whose turn for a connection comes after the window has closed is not connected to")
    func listedDeviceWaitingPastTheWindowIsNotAsked() async {
        // 100 listed devices never answer and all want a connection at once; the app allows
        // 60 at a time, so the last 40 get their turn after the 0.2 s window has closed.
        let asked = ConnectCounter()
        let phase = TCPProbeScanPhase(
            maxConcurrentHosts: 100,
            timing: .init(discovery: .milliseconds(200), listedDevicePorts: .milliseconds(200))
        ) { ip, _, timeout, _ in
            await asked.record(ip)
            try? await Task.sleep(for: timeout)
            return nil
        }
        let accumulator = ScanAccumulator()
        let listed = (1...100).map { "10.0.0.\($0)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

        #expect(await asked.addresses.count <= 60)
    }

    @Test("run by the scan engine, 512 answering devices are all measured, 16 at a time")
    func largeNetworkIsMeasuredSixteenAtATime() async {
        // Counts, not a stopwatch: a slow test host changes how long this takes, not how
        // many readings are in flight.
        // Its own 240 connection slots: the app's 60 drop to 15 on a test host under critical
        // thermal pressure, below the 16 this expects; 240 leave 60 even then.
        let network = ReadingLoad()
        let phase = TCPProbeScanPhase(
            timing: .init(latencyRefinement: .zero),
            budget: ConnectionBudget(limit: 240)
        ) { ip, port, _, _ in
            guard port == 80 else { return nil }
            return await network.connect(to: ip)
        }
        let ips = (0..<512).map { "10.0.\($0 / 256).\($0 % 256)" }
        let engine = ScanEngine()
        for ip in ips {
            await engine.accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }
        let pipeline = ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])

        let devices = await engine.scan(pipeline: pipeline, context: Self.context(hosts: ips)) { _, _ in }

        #expect(devices.count == 512)
        #expect(devices.filter { $0.latency == nil }.isEmpty)
        #expect(await network.peakReadings == 16)
    }

    @Test("run by the scan engine, a network too slow to measure in time ends on the deadline with every device still listed")
    func overCapacityEndsOnTheDeadline() async {
        // 400 devices answer in 50 ms. Reading them all takes at least 1.5 s at 13 at a
        // time, and the phase has 1.5 s for finding their ports as well.
        let phase = TCPProbeScanPhase(
            timing: .init(phase: .milliseconds(1500), listedDevicePorts: .milliseconds(500), latencyRefinement: .zero)
        ) { _, port, _, _ in
            guard port == 80 else { return nil }
            try? await Task.sleep(for: .milliseconds(50))
            return 50
        }
        let ips = (0..<400).map { "10.0.\($0 / 256).\($0 % 256)" }
        let engine = ScanEngine()
        for ip in ips {
            await engine.accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }
        let pipeline = ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])

        let started = ContinuousClock.now
        let devices = await engine.scan(pipeline: pipeline, context: Self.context(hosts: ips)) { _, _ in }
        let elapsed = ContinuousClock.now - started

        let measured = devices.filter { $0.latency != nil }.count
        #expect(elapsed < .seconds(5))
        #expect(devices.count == 400)
        #expect(measured > 0)
        #expect(measured < 400)
    }

    @Test("a device another phase lists while the probe loop runs is still asked for a port and measured")
    func deviceListedDuringTheProbeLoopIsMeasured() async {
        let accumulator = ScanAccumulator()
        let phase = TCPProbeScanPhase { ip, port, _, _ in
            if ip == "10.0.0.1" {
                // Stands in for SSDP finding a device while this phase probes.
                await accumulator.upsert(Self.knownDevice("10.0.0.9"), confirmsPresence: false)
            }
            return port == 80 ? 4 : nil
        }

        await phase.execute(context: Self.context(hosts: ["10.0.0.1"]), accumulator: accumulator) { _ in }

        let listed = await accumulator.snapshot().first { $0.ipAddress == "10.0.0.9" }
        #expect(listed?.latency == 4)
        #expect(listed?.isCached == false)
    }

    @Test("the latency pass reads 4 devices at a time up to 128 devices, then more, and never more than 16")
    func latencyPassConcurrencyGrowsWithTheNetwork() {
        #expect(TCPProbeScanPhase.latencyPassConcurrency(deviceCount: 1) == 4)
        #expect(TCPProbeScanPhase.latencyPassConcurrency(deviceCount: 128) == 4)
        #expect(TCPProbeScanPhase.latencyPassConcurrency(deviceCount: 254) == 8)
        #expect(TCPProbeScanPhase.latencyPassConcurrency(deviceCount: 512) == 16)
        #expect(TCPProbeScanPhase.latencyPassConcurrency(deviceCount: 32_766) == 16)
    }

    @Test("run by the scan engine, a network where every step is slow still ends on the phase deadline")
    func everyStepSlowStillEndsOnTheDeadline() async {
        // 100 unlisted hosts and 100 listed devices never answer; 200 listed devices answer
        // in 50 ms. Each step runs out its share of a 3 s phase.
        let phase = TCPProbeScanPhase(
            timing: .init(
                phase: .seconds(3),
                discovery: .milliseconds(400),
                listedDevicePorts: .milliseconds(1500)
            )
        ) { ip, port, timeout, _ in
            guard ip.hasPrefix("10.1."), port == 80 else {
                try? await Task.sleep(for: timeout)
                return nil
            }
            try? await Task.sleep(for: .milliseconds(50))
            return 50
        }
        let unlisted = (1...100).map { "10.0.0.\($0)" }
        let silent = (1...100).map { "10.2.0.\($0)" }
        let answering = (1...200).map { "10.1.0.\($0)" }
        let engine = ScanEngine()
        // Listed devices are asked in the order they were listed. The answering ones are
        // first here; `listedDeviceBehindSilentOnesIsReached` covers the other order.
        for ip in answering + silent {
            await engine.accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }
        let pipeline = ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])

        let started = ContinuousClock.now
        let devices = await engine.scan(
            pipeline: pipeline,
            context: Self.context(hosts: unlisted + silent + answering)
        ) { _, _ in }
        let elapsed = ContinuousClock.now - started

        #expect(elapsed < .seconds(8))
        #expect(devices.count == 300)
        #expect(devices.contains { $0.latency == 50 })
    }

    @Test("the phase asks the engine for 60 s, and discovery plus the listed devices' extra time leave the latency pass 25 s")
    func phaseDeadline() {
        let timing = TCPProbeScanPhase.Timing()
        #expect(TCPProbeScanPhase().timeout == .seconds(60))
        #expect(timing.phase - timing.discovery - timing.listedDevicePorts == .seconds(25))
    }

    /// A device an earlier phase listed without a latency.
    fileprivate static func knownDevice(_ ip: String) -> DiscoveredDevice {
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

    fileprivate static func context(hosts: [String]) -> ScanContext {
        ScanContext(hosts: hosts, subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: nil)
    }
}

// MARK: - Discovery on shared connection slots (review round 4)

extension TCPProbeLatencyPassTests {
    @Test("with no host to probe, a listed device behind 300 that never answer is still reached, as on main")
    func listedDeviceBehindSilentOnesIsReached() async {
        // Slots as under critical thermal pressure: 15 connections, 10 hosts at a time. 300
        // listed devices fail their connects after 20 ms each (0.6 s for all of them), then
        // comes one that answers. Nothing is unlisted, so the listed devices have until the
        // 3 s discovery mark.
        let phase = TCPProbeScanPhase(
            maxConcurrentHosts: 10,
            timing: .init(phase: .seconds(8), discovery: .seconds(3), listedDevicePorts: .milliseconds(400)),
            budget: ConnectionBudget(limit: 15)
        ) { ip, port, _, _ in
            if ip == "10.9.9.9" { return port == 80 ? 6 : nil }
            try? await Task.sleep(for: .milliseconds(20))
            return nil
        }
        let accumulator = ScanAccumulator()
        let listed = (0..<300).map { "10.1.\($0 / 250).\($0 % 250 + 1)" } + ["10.9.9.9"]
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

        let last = await accumulator.snapshot().first { $0.ipAddress == "10.9.9.9" }
        #expect(last?.latency == 6)
        #expect(last?.isCached == false)
    }

    @Test("after probing runs to its deadline, listed devices are asked only for the extra time they are given")
    func listedDevicesStopBeingAskedWhenTheirTimeIsUp() async {
        // 20 unlisted hosts never answer, so probing runs to its 0.3 s deadline. 100 listed
        // devices never answer either, 10 at a time, 0.5 s each: asking them all would take
        // 5 s, and they are given 0.3 s.
        let asked = ConnectCounter()
        let phase = TCPProbeScanPhase(
            maxConcurrentHosts: 10,
            timing: .init(discovery: .milliseconds(300), listedDevicePorts: .milliseconds(300)),
            budget: ConnectionBudget(limit: 240)
        ) { ip, _, timeout, _ in
            await asked.record(ip)
            try? await Task.sleep(for: timeout)
            return nil
        }
        let accumulator = ScanAccumulator()
        let listed = (1...100).map { "10.1.0.\($0)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }
        let unlisted = (1...20).map { "10.0.0.\($0)" }

        await phase.execute(context: Self.context(hosts: unlisted + listed), accumulator: accumulator) { _ in }

        let listedAsked = await asked.addresses.filter { $0.hasPrefix("10.1.") }.count
        #expect(listedAsked >= 1)
        #expect(listedAsked <= 20)
    }

    @Test("listed devices that never answer don't cost the probe loop a host it reaches without them")
    func listedDevicesDoNotSlowTheProbeLoop() async throws {
        // 15 connection slots, 10 hosts at a time, 1 s of discovery. Unlisted hosts fail
        // their connects after 20 ms; listed devices hold a connection for 200 ms.
        func run(listed: [String], answering: String?) async -> (asked: Set<String>, devices: [DiscoveredDevice]) {
            let asked = ConnectCounter()
            let phase = TCPProbeScanPhase(
                maxConcurrentHosts: 10,
                timing: .init(phase: .seconds(8), discovery: .seconds(1), listedDevicePorts: .seconds(1)),
                budget: ConnectionBudget(limit: 15)
            ) { ip, port, _, _ in
                await asked.record(ip)
                if ip == answering { return port == 80 ? 5 : nil }
                try? await Task.sleep(for: .milliseconds(ip.hasPrefix("10.1.") ? 200 : 20))
                return nil
            }
            let accumulator = ScanAccumulator()
            for ip in listed {
                await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
            }
            let unlisted = (0..<2000).map { "10.0.\($0 / 250).\($0 % 250 + 1)" }
            await phase.execute(context: Self.context(hosts: unlisted + listed), accumulator: accumulator) { _ in }
            return await (asked.addresses, accumulator.snapshot())
        }

        // Without listed devices, how far down the list does the probe loop get?
        let alone = await run(listed: [], answering: nil)
        let reach = alone.asked.count
        try #require(reach >= 20 && reach < 2000)

        // The host 70% of the way there answers. With 200 silent listed devices in the same
        // scan it must still be found.
        let index = reach * 7 / 10
        let answering = "10.0.\(index / 250).\(index % 250 + 1)"
        let listed = (0..<200).map { "10.1.0.\($0 + 1)" }
        let together = await run(listed: listed, answering: answering)

        #expect(together.devices.first { $0.ipAddress == answering }?.latency == 5)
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

/// Port 80 of every device answers in 5 ms. The first connect to a device finds its port;
/// the ones after it are latency readings, and the most in flight at once is recorded.
private actor ReadingLoad {
    private var found: Set<String> = []
    private var readingsInFlight = 0
    private(set) var peakReadings = 0

    func connect(to ip: String) async -> Double {
        let isReading = !found.insert(ip).inserted
        if isReading {
            readingsInFlight += 1
            peakReadings = max(peakReadings, readingsInFlight)
        }
        try? await Task.sleep(for: .milliseconds(5))
        if isReading {
            readingsInFlight -= 1
        }
        return 5
    }
}

/// The addresses connected to, in order.
private actor ConnectOrder {
    private(set) var order: [String] = []

    func record(_ ip: String) {
        order.append(ip)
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

/// Counts the connects made to each address.
private actor ConnectCounter {
    private var counts: [String: Int] = [:]

    func record(_ ip: String) {
        counts[ip, default: 0] += 1
    }

    func count(for ip: String) -> Int {
        counts[ip, default: 0]
    }

    var addresses: Set<String> {
        Set(counts.keys)
    }
}
