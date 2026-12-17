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

    @Test("a scan cancelled with every connection slot in use and more connects waiting gives them all back", arguments: [60, 15])
    func cancelledScanReleasesItsSlots(slots: Int) async {
        // Connects never finish until the scan is cancelled, so the budget fills and stays full.
        let budget = Self.fixedBudget(slots)
        let gate = Gate()
        let phase = TCPProbeScanPhase(maxConcurrentHosts: slots * 2, budget: budget) { _, _, _, _ in
            await gate.wait()
            return nil
        }
        let unlisted = (0..<400).map { "10.0.\($0 / 250).\($0 % 250 + 1)" }

        let scan = Task {
            await phase.execute(context: Self.context(hosts: unlisted), accumulator: ScanAccumulator()) { _ in }
        }
        await Self.waitUntilFull(budget, slots: slots)
        #expect(await budget.activeCount == slots)
        #expect(await budget.waitingCount > 0)
        scan.cancel()
        await scan.value

        #expect(await budget.activeCount == 0)
        #expect(await budget.waitingCount == 0)
    }

    @Test("a scan cancelled while listed devices fill every connection slot gives them all back", arguments: [60, 15])
    func scanCancelledInTheListedSweepReleasesItsSlots(slots: Int) async {
        // Nothing unlisted, so the scan is in the listed sweep when it is cancelled.
        let budget = Self.fixedBudget(slots)
        let gate = Gate()
        let phase = TCPProbeScanPhase(maxConcurrentHosts: slots * 2, budget: budget) { _, _, _, _ in
            await gate.wait()
            return nil
        }
        let accumulator = ScanAccumulator()
        let listed = (0..<400).map { "10.1.\($0 / 250).\($0 % 250 + 1)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        let scan = Task {
            await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }
        }
        await Self.waitUntilFull(budget, slots: slots)
        #expect(await budget.activeCount == slots)
        #expect(await budget.waitingCount > 0)
        scan.cancel()
        await scan.value

        #expect(await budget.activeCount == 0)
        #expect(await budget.waitingCount == 0)
    }

    @Test("run by the scan engine, 20,000 silent listed devices past their deadline don't cost the one that answered its latency")
    func listedDevicesPastTheDeadlineAreNotAsked() async {
        // The first listed device answers; the other 20,000 never do. They have 0.3 s.
        let asked = ConnectLog()
        let phase = TCPProbeScanPhase(
            timing: .init(phase: .seconds(6), discovery: .milliseconds(300), listedDevicePorts: .milliseconds(300)),
            budget: Self.fixedBudget()
        ) { ip, port, _, _ in
            await asked.record(ip)
            if ip == "10.1.0.1" { return port == 80 ? 5 : nil }
            try? await Task.sleep(for: .milliseconds(20))
            return nil
        }
        let listed = (0...20000).map { "10.1.\($0 / 250).\($0 % 250 + 1)" }
        let engine = ScanEngine()
        for ip in listed {
            await engine.accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }
        let pipeline = ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])

        let devices = await engine.scan(pipeline: pipeline, context: Self.context(hosts: listed)) { _, _ in
            try? await Task.sleep(for: .milliseconds(1))
        }

        #expect(devices.first { $0.ipAddress == "10.1.0.1" }?.latency == 5)
        #expect(await asked.addresses.count < 10000)
    }

    // MARK: - Every connect holds a connection slot

    @Test("asking listed devices for a port fills the connection slots and never has more connects in flight", arguments: [60, 15])
    func listedSweepStaysInsideTheBudget(slots: Int) async {
        // More devices at a time than slots, so only the budget holds the connects back.
        // What is counted is fake connects in flight, not sockets.
        let load = ConnectLog()
        let phase = TCPProbeScanPhase(maxConcurrentHosts: slots * 2, budget: Self.fixedBudget(slots)) { ip, _, _, _ in
            await load.begin(ip)
            try? await Task.sleep(for: .milliseconds(30))
            await load.end()
            return nil
        }
        let accumulator = ScanAccumulator()
        let listed = (0..<300).map { "10.1.\($0 / 250).\($0 % 250 + 1)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

        #expect(await load.peakInFlight == slots)
        #expect(await load.addresses.count == 300)
    }

    @Test(
        "with listed devices filling every slot and more waiting, something else that asks for a slot gets one before they are done",
        arguments: [60, 15]
    )
    func anotherWaiterGetsASlotDuringTheListedSweep(slots: Int) async {
        let budget = Self.fixedBudget(slots)
        let gate = Gate()
        let asked = ConnectLog()
        let phase = TCPProbeScanPhase(maxConcurrentHosts: slots * 2, budget: budget) { ip, _, _, _ in
            await asked.record(ip)
            await gate.wait()
            return nil
        }
        let accumulator = ScanAccumulator()
        let listed = (0..<2000).map { "10.1.\($0 / 250).\($0 % 250 + 1)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        let scan = Task {
            await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }
        }
        await Self.waitUntilFull(budget, slots: slots)
        #expect(await budget.activeCount == slots)
        let sweepWaiters = await budget.waitingCount
        #expect(sweepWaiters > 0)

        // The other asker queues behind the sweep's waiters; then connects start finishing.
        let other = Task { () -> Int in
            await budget.acquire()
            let askedSoFar = await asked.addresses.count
            await budget.release()
            return askedSoFar
        }
        await Self.waitUntil { await budget.waitingCount > sweepWaiters }
        #expect(await budget.waitingCount > sweepWaiters)
        await gate.open()

        #expect(await other.value < 2000)
        await scan.value
        #expect(await budget.activeCount == 0)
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
    fileprivate static func answering(slow: String) -> TCPProbeScanPhase.TimedConnect {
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

    /// Waits, for 10 s at most, until every slot is held and more connects are waiting.
    fileprivate static func waitUntilFull(_ budget: ConnectionBudget, slots: Int) async {
        await waitUntil {
            let active = await budget.activeCount
            let waiting = await budget.waitingCount
            return active == slots && waiting > 0
        }
    }

    fileprivate static func waitUntil(_ condition: @Sendable () async -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while await !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Connection slots that thermal pressure on the test host doesn't reduce.
    fileprivate static func fixedBudget(_ slots: Int = 60) -> ConnectionBudget {
        ConnectionBudget(limit: slots, appliesThermalLimit: false)
    }

    /// A device an earlier phase listed without a latency.
    fileprivate static func knownDevice(_ ip: String) -> DiscoveredDevice {
        DiscoveredDevice(ipAddress: ip, hostname: nil, vendor: nil, macAddress: nil, latency: nil, discoveredAt: Date(), source: .local)
    }

    fileprivate static func context(hosts: [String]) -> ScanContext {
        ScanContext(hosts: hosts, subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: nil)
    }
}

extension TCPProbeDiscoveryLimitsTests {
    // MARK: - Listed devices are asked one port at a time

    @Test("every listed device is asked on one port before any is asked on a second")
    func listedDevicesAreAskedBreadthFirst() async {
        // 60 silent listed devices, then one that answers any port.
        let log = ConnectLog()
        let phase = TCPProbeScanPhase(maxConcurrentHosts: 10, budget: Self.fixedBudget(15)) { ip, port, _, _ in
            await log.record(ip, port: port)
            if ip == "10.1.1.1" { return 5 }
            try? await Task.sleep(for: .milliseconds(20))
            return nil
        }
        let accumulator = ScanAccumulator()
        let listed = (1...60).map { "10.1.0.\($0)" } + ["10.1.1.1"]
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

        // The first connect to a device already connected to, against the last device's first.
        let order = await log.order
        var seen: Set<String> = []
        let firstSecondTry = order.firstIndex { !seen.insert($0.ip).inserted }
        let lastFirstTry = order.firstIndex { $0.ip == "10.1.1.1" }
        #expect(lastFirstTry != nil)
        #expect(firstSecondTry != nil)
        if let lastFirstTry, let firstSecondTry {
            #expect(lastFirstTry < firstSecondTry)
        }
        #expect(await accumulator.snapshot().first { $0.ipAddress == "10.1.1.1" }?.latency == 5)
    }

    @Test(
        "at real timeouts, a listed device that answers behind silent ones is reached within 5 s",
        arguments: [(slots: 60, silent: 200), (slots: 15, silent: 50)]
    )
    func listedDeviceBehindSilentOnesIsReachedAtRealTimeouts(slots: Int, silent: Int) async {
        // Silent devices hold each connect for its whole timeout (500 ms). One first try each
        // takes about 1.7 s here; four connects each would take 6.7 s, past the 5 s they have.
        let phase = TCPProbeScanPhase(
            maxConcurrentHosts: slots,
            timing: .init(discovery: .seconds(5)),
            budget: Self.fixedBudget(slots)
        ) { ip, _, timeout, _ in
            if ip == "10.9.9.9" { return 5 }
            try? await Task.sleep(for: timeout)
            return nil
        }
        let accumulator = ScanAccumulator()
        let listed = (0..<silent).map { "10.1.\($0 / 250).\($0 % 250 + 1)" } + ["10.9.9.9"]
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

        let reached = await accumulator.snapshot().first { $0.ipAddress == "10.9.9.9" }
        #expect(reached?.latency == 5)
        #expect(reached?.isCached == false)
    }

    @Test("a slow listed device that answers only on 443 is found on every scan, though three fast devices answer first")
    func slowListedDeviceOnALaterPortKeepsItsTimeout() async {
        // Three devices answer any port in 5 ms, which brings the network's timeout down to
        // 100 ms. The fourth answers only 443, in 300 ms: inside the 500 ms it started with.
        // Four scans, so its 443 try comes first, second, third and last.
        for _ in 0..<4 {
            let phase = TCPProbeScanPhase(budget: Self.fixedBudget(), portRotation: nil) { ip, port, timeout, _ in
                guard ip == "10.1.0.4" else {
                    try? await Task.sleep(for: .milliseconds(5))
                    return 5
                }
                guard port == 443, timeout >= .milliseconds(300) else {
                    try? await Task.sleep(for: min(timeout, .milliseconds(100)))
                    return nil
                }
                try? await Task.sleep(for: .milliseconds(300))
                return 300
            }
            let accumulator = ScanAccumulator()
            let listed = (1...4).map { "10.1.0.\($0)" }
            for ip in listed {
                await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
            }

            await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

            let slow = await accumulator.snapshot().first { $0.ipAddress == "10.1.0.4" }
            #expect(slow?.isCached == false)
            #expect(slow?.latency == 300)
        }
    }

    @Test(
        "over four scans in a row, a listed device that answers on one port only is found, when a scan has time for one port each",
        arguments: [
            (slots: 60, hosts: 40, highPort: false), (slots: 60, hosts: 40, highPort: true),
            (slots: 15, hosts: 10, highPort: false), (slots: 15, hosts: 10, highPort: true)
        ]
    )
    func laterPortOnlyDeviceIsFoundAcrossScans(slots: Int, hosts: Int, highPort: Bool) async {
        // The first listed device answers only 443 (or only the high port). Enough silent
        // devices follow that the 0.3 s window is one connect each at real 500 ms timeouts.
        var scansThatFoundIt = 0
        var firstPorts: Set<UInt16> = []
        for _ in 0..<4 {
            let log = ConnectLog()
            let phase = TCPProbeScanPhase(
                maxConcurrentHosts: hosts,
                timing: .init(discovery: .milliseconds(300), listedDevicePorts: .milliseconds(300)),
                budget: Self.fixedBudget(slots),
                portRotation: nil
            ) { ip, port, timeout, _ in
                await log.record(ip, port: port)
                if ip == "10.9.9.9", highPort ? port >= 33000 : port == 443 { return 5 }
                try? await Task.sleep(for: timeout)
                return nil
            }
            let accumulator = ScanAccumulator()
            let listed = ["10.9.9.9"] + (0..<(hosts * 2)).map { "10.1.\($0 / 250).\($0 % 250 + 1)" }
            for ip in listed {
                await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
            }

            await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

            if let first = await log.order.first(where: { $0.ip == "10.9.9.9" }) {
                firstPorts.insert(first.port)
            }
            let device = await accumulator.snapshot().first { $0.ipAddress == "10.9.9.9" }
            if device?.isCached == false, device?.latency == 5 {
                scansThatFoundIt += 1
            }
        }

        #expect(scansThatFoundIt >= 1)
        // Its first try was not on the same port every scan.
        #expect(firstPorts.count > 1)
    }

    @Test(
        "once a listed device that answers on one port only is found, every later scan finds it",
        arguments: [
            (slots: 60, hosts: 40, highPort: false), (slots: 60, hosts: 40, highPort: true),
            (slots: 15, hosts: 10, highPort: false), (slots: 15, hosts: 10, highPort: true)
        ]
    )
    func deviceFoundOnceIsFoundOnEveryLaterScan(slots: Int, hosts: Int, highPort: Bool) async {
        // As above: a scan has time for one connect per device. Eight scans in a row, which
        // share what they remember, as the apps' scans do.
        let memory = AnsweringPortMemory()
        var found: [Bool] = []
        for _ in 0..<8 {
            let phase = TCPProbeScanPhase(
                maxConcurrentHosts: hosts,
                timing: .init(discovery: .milliseconds(300), listedDevicePorts: .milliseconds(300)),
                budget: Self.fixedBudget(slots),
                answeringPorts: memory,
                portRotation: nil
            ) { ip, port, timeout, _ in
                if ip == "10.77.7.7", highPort ? port >= 33000 : port == 443 { return 5 }
                try? await Task.sleep(for: timeout)
                return nil
            }
            let accumulator = ScanAccumulator()
            let listed = ["10.77.7.7"] + (0..<(hosts * 2)).map { "10.77.\($0 / 250).\($0 % 250 + 1)" }
            for ip in listed {
                await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
            }

            await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

            let device = await accumulator.snapshot().first { $0.ipAddress == "10.77.7.7" }
            found.append(device?.isCached == false && device?.latency == 5)
        }

        let firstFind = found.firstIndex(of: true)
        #expect(firstFind != nil)
        if let firstFind {
            #expect(firstFind < 4)
            #expect(found[firstFind...].allSatisfy { $0 })
        }
    }

    @Test("a remembered port that no longer answers costs one connect, and the port that does answer replaces it")
    func staleRememberedPortCostsOneConnect() async {
        let memory = AnsweringPortMemory()
        memory.remember(22, for: "10.1.0.1")
        let log = ConnectLog()
        let phase = TCPProbeScanPhase(budget: Self.fixedBudget(), answeringPorts: memory) { ip, port, _, _ in
            await log.record(ip, port: port)
            return port == 443 ? 5 : nil
        }
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.1.0.1"), confirmsPresence: false)

        await phase.execute(context: Self.context(hosts: ["10.1.0.1"]), accumulator: accumulator) { _ in }

        let tried = await log.order.map(\.port)
        #expect(tried.first == 22)
        #expect(tried.filter { $0 == 22 }.count == 1)
        #expect(await accumulator.snapshot().first?.latency == 5)
        #expect(memory.port(for: "10.1.0.1") == 443)
    }

    @Test("the port an unlisted host was found on is the first one it is asked on once it is listed")
    func portFoundByProbingIsAskedFirstNextScan() async {
        // Scan 1 finds the host on 8080 by probing. In scan 2 another phase has listed it.
        let memory = AnsweringPortMemory()
        let log = ConnectLog()
        let connect: TCPProbeScanPhase.TimedConnect = { ip, port, _, _ in
            await log.record(ip, port: port)
            return port == 8080 ? 5 : nil
        }
        let first = TCPProbeScanPhase(budget: Self.fixedBudget(), answeringPorts: memory, timedConnect: connect)
        await first.execute(context: Self.context(hosts: ["10.0.0.9"]), accumulator: ScanAccumulator()) { _ in }
        #expect(memory.port(for: "10.0.0.9") == 8080)
        let connectsInFirstScan = await log.connectCount

        let second = TCPProbeScanPhase(budget: Self.fixedBudget(), answeringPorts: memory, timedConnect: connect)
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.0.0.9"), confirmsPresence: false)
        await second.execute(context: Self.context(hosts: ["10.0.0.9"]), accumulator: accumulator) { _ in }

        #expect(await log.order[connectsInFirstScan].port == 8080)
        #expect(await accumulator.snapshot().first?.latency == 5)
    }

    @Test("the memory of answering ports starts again when it is full")
    func answeringPortMemoryIsBounded() {
        let memory = AnsweringPortMemory()
        for index in 0..<AnsweringPortMemory.capacity {
            memory.remember(80, for: "host-\(index)")
        }
        memory.remember(443, for: "one-more")

        #expect(memory.port(for: "host-0") == nil)
        #expect(memory.port(for: "one-more") == 443)
    }

    // MARK: - The latency pass

    @Test("the latency pass reads no more devices at a time than the caller's host limit", arguments: [1, 8])
    func latencyPassKeepsToTheHostLimit(hostLimit: Int) async {
        // 512 devices: the pass would read 16 at a time by itself.
        let load = ConnectLog()
        let phase = TCPProbeScanPhase(maxConcurrentHosts: hostLimit, budget: Self.fixedBudget()) { ip, port, _, _ in
            guard port == 80 else { return nil }
            if await load.isFirst(ip) { return 5 }
            await load.begin(ip)
            try? await Task.sleep(for: .milliseconds(2))
            await load.end()
            return 5
        }
        let accumulator = ScanAccumulator()
        let listed = (0..<512).map { "10.1.\($0 / 250).\($0 % 250 + 1)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

        #expect(await load.peakInFlight == hostLimit)
        #expect(await accumulator.snapshot().filter { $0.latency == 5 }.count == 512)
    }

    @Test("every device gets its first reading before any gets a second")
    func everyDeviceIsReadOnceBeforeAnyIsReadAgain() async {
        // 128 devices answer any port. Readings are logged in the order they start.
        let log = ConnectLog()
        let phase = TCPProbeScanPhase(budget: Self.fixedBudget()) { ip, _, _, _ in
            if await log.isFirst(ip) { return 5 }
            await log.record(ip)
            try? await Task.sleep(for: .milliseconds(2))
            return 5
        }
        let accumulator = ScanAccumulator()
        let listed = (0..<128).map { "10.1.0.\($0 + 1)" }
        for ip in listed {
            await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
        }

        await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }

        let readings = await log.order.map(\.ip)
        var read: Set<String> = []
        let firstSecondReading = readings.firstIndex { !read.insert($0).inserted }
        #expect(Set(readings).count == 128)
        #expect(firstSecondReading == 128)
    }

    @Test("a device whose first reading gets no answer still gets a latency from the readings after it")
    func deviceThatMissesOneReadingIsReadAgain() async {
        // The connect that finds the device answers; the first reading doesn't; the next two do.
        let script = ReadingScript([1, nil, 7, 5])
        let phase = TCPProbeScanPhase(budget: Self.fixedBudget()) { _, _, _, _ in
            await script.next()
        }
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.1.0.1"), confirmsPresence: false)

        await phase.execute(context: Self.context(hosts: ["10.1.0.1"]), accumulator: accumulator) { _ in }

        #expect(await accumulator.snapshot().first?.latency == 5)
    }
}

/// What the fake network saw: which addresses were connected to, how many connects were in
/// flight at once, and each progress report with the number of connects before it.
private actor ConnectLog {
    private(set) var addresses: Set<String> = []
    private(set) var connectCount = 0
    private(set) var peakInFlight = 0
    private(set) var progress: [(value: Double, connectsBefore: Int)] = []
    private(set) var order: [(ip: String, port: UInt16)] = []
    private var inFlight = 0

    func record(_ ip: String, port: UInt16 = 0) {
        addresses.insert(ip)
        order.append((ip, port))
        connectCount += 1
    }

    /// True for the first connect to `ip` (the one that finds its port), false for readings.
    func isFirst(_ ip: String) -> Bool {
        addresses.insert(ip).inserted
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

/// Holds fake connects until it is opened or their scan is cancelled.
private actor Gate {
    private var isOpen = false

    func open() {
        isOpen = true
    }

    nonisolated func wait() async {
        while await !isOpen, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Answers connects from a list, in order; nil is a connect that gets no answer.
private actor ReadingScript {
    private var readings: [Double?]

    init(_ readings: [Double?]) {
        self.readings = readings
    }

    func next() -> Double? {
        readings.isEmpty ? nil : readings.removeFirst()
    }
}
