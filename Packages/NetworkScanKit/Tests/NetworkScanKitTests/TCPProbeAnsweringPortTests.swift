import Foundation
@testable import NetworkScanKit
import Testing

/// The TCP probe asks a listed device first on the port it last answered on (#728). Fake
/// connects only; nothing leaves the machine.
@Suite("TCPProbeScanPhase remembered answering port (#728)")
struct TCPProbeAnsweringPortTests {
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
                answeringPorts: memory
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
        memory.remember(22, connectMs: 5, for: "10.1.0.1")
        let log = PortLog()
        let phase = TCPProbeScanPhase(budget: Self.fixedBudget(), answeringPorts: memory) { _, port, _, _ in
            await log.record(port)
            return port == 443 ? 5 : nil
        }
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.1.0.1"), confirmsPresence: false)

        await phase.execute(context: Self.context(hosts: ["10.1.0.1"]), accumulator: accumulator) { _ in }

        let tried = await log.ports
        #expect(tried.first == 22)
        #expect(tried.filter { $0 == 22 }.count == 1)
        #expect(await accumulator.snapshot().first?.latency == 5)
        #expect(memory.answer(for: "10.1.0.1")?.port == 443)
    }

    @Test("the port an unlisted host was found on is the first one it is asked on once it is listed")
    func portFoundByProbingIsAskedFirstNextScan() async {
        // Scan 1 finds the host on 8080 by probing. In scan 2 another phase has listed it.
        let memory = AnsweringPortMemory()
        let log = PortLog()
        let connect: TCPProbeScanPhase.TimedConnect = { _, port, _, _ in
            await log.record(port)
            return port == 8080 ? 5 : nil
        }
        let first = TCPProbeScanPhase(budget: Self.fixedBudget(), answeringPorts: memory, timedConnect: connect)
        await first.execute(context: Self.context(hosts: ["10.0.0.9"]), accumulator: ScanAccumulator()) { _ in }
        #expect(memory.answer(for: "10.0.0.9")?.port == 8080)
        let connectsInFirstScan = await log.ports.count

        let second = TCPProbeScanPhase(budget: Self.fixedBudget(), answeringPorts: memory, timedConnect: connect)
        let accumulator = ScanAccumulator()
        await accumulator.upsert(Self.knownDevice("10.0.0.9"), confirmsPresence: false)
        await second.execute(context: Self.context(hosts: ["10.0.0.9"]), accumulator: accumulator) { _ in }

        #expect(await log.ports[connectsInFirstScan] == 8080)
        #expect(await accumulator.snapshot().first?.latency == 5)
    }

    @Test(
        "a remembered device that misses one scan is asked on its port first again on the next",
        arguments: [false, true]
    )
    func oneMissedScanKeepsTheRememberedPort(anotherDeviceAnswers: Bool) async {
        // Scan 1 finds the device on 443, with time for every port. In scan 2 it is silent and
        // its connect runs out inside the scan's time. Scan 3 has time for one connect each.
        let memory = AnsweringPortMemory()
        let silent = Flag()
        let connect: TCPProbeScanPhase.TimedConnect = { ip, port, timeout, _ in
            if ip == "10.77.7.7", port == 443, await !silent.isOn { return 5 }
            if ip == "10.77.8.8" { return 5 }
            try? await Task.sleep(for: timeout)
            return nil
        }
        func scan(_ listed: [String], window: Duration) async -> DiscoveredDevice? {
            let phase = TCPProbeScanPhase(
                maxConcurrentHosts: 10,
                timing: .init(discovery: window, listedDevicePorts: window),
                budget: Self.fixedBudget(15),
                answeringPorts: memory,
                timedConnect: connect
            )
            let accumulator = ScanAccumulator()
            for ip in listed {
                await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
            }
            await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }
            return await accumulator.snapshot().first { $0.ipAddress == "10.77.7.7" }
        }
        let crowd = ["10.77.7.7"] + (anotherDeviceAnswers ? ["10.77.8.8"] : []) + (0..<20).map { "10.77.0.\($0 + 1)" }

        #expect(await scan(["10.77.7.7"], window: .seconds(5))?.latency == 5)
        await silent.set(true)
        #expect(await scan(crowd, window: .milliseconds(800))?.isCached == true)
        await silent.set(false)
        let back = await scan(crowd, window: .milliseconds(300))

        #expect(back?.isCached == false)
        #expect(back?.latency == 5)
    }

    @Test("a remembered device that answers slowly is given the time it took last scan")
    func slowRememberedDeviceKeepsItsTime() async {
        // Scan 1 finds the device on 443 in 300 ms. In scan 2 twelve devices answer in 5 ms
        // before its turn, one at a time, which brings the network's timeout down to 100 ms.
        let memory = AnsweringPortMemory()
        let connect: TCPProbeScanPhase.TimedConnect = { ip, port, timeout, _ in
            guard ip == "10.77.7.7" else { return 5 }
            guard port == 443, timeout >= .milliseconds(300) else {
                try? await Task.sleep(for: timeout)
                return nil
            }
            try? await Task.sleep(for: .milliseconds(300))
            return 300
        }
        func scan(_ listed: [String]) async -> DiscoveredDevice? {
            let phase = TCPProbeScanPhase(
                maxConcurrentHosts: 1,
                budget: Self.fixedBudget(),
                answeringPorts: memory,
                timedConnect: connect
            )
            let accumulator = ScanAccumulator()
            for ip in listed {
                await accumulator.upsert(Self.knownDevice(ip), confirmsPresence: false)
            }
            await phase.execute(context: Self.context(hosts: listed), accumulator: accumulator) { _ in }
            return await accumulator.snapshot().first { $0.ipAddress == "10.77.7.7" }
        }

        #expect(await scan(["10.77.7.7"])?.latency == 300)
        let second = await scan((0..<12).map { "10.77.0.\($0 + 1)" } + ["10.77.7.7"])

        #expect(second?.isCached == false)
        #expect(second?.latency == 300)
    }

    @Test("the memory of answering ports starts again when it is full")
    func answeringPortMemoryIsBounded() {
        let memory = AnsweringPortMemory()
        for index in 0..<AnsweringPortMemory.capacity {
            memory.remember(80, connectMs: 5, for: "host-\(index)")
        }
        memory.remember(443, connectMs: 5, for: "one-more")

        #expect(memory.answer(for: "host-0") == nil)
        #expect(memory.answer(for: "one-more")?.port == 443)
    }

    @Test("a remembered port is kept however often it misses, and takes turns with the rotation after two misses")
    func rememberedPortIsNeverDroppedForMissing() {
        let memory = AnsweringPortMemory()
        let ports: [UInt16] = [80, 443, 22, 40000]
        memory.remember(8080, connectMs: 5, for: "a")
        var firstPorts: [UInt16] = []
        for _ in 0..<9 {
            let plan = memory.plan(for: "a", probePorts: ports)
            firstPorts.append(plan.ports[0])
            memory.recordUnanswered(plan, connectsMade: 1)
        }

        #expect(firstPorts == [8080, 8080, 80, 8080, 443, 8080, 22, 8080, 40000])
        #expect(memory.answer(for: "a")?.port == 8080)
    }

    @Test("a miss from a plan made before the address answered on a new port changes nothing")
    func outOfDateMissIsIgnored() {
        let memory = AnsweringPortMemory()
        let ports: [UInt16] = [80, 443, 22, 40000]
        let older = memory.plan(for: "a", probePorts: ports)
        memory.remember(22, connectMs: 5, for: "a")
        let afterAnswer = memory.plan(for: "a", probePorts: ports).ports

        memory.recordUnanswered(older, connectsMade: 4)
        memory.recordUnanswered(older, connectsMade: 4)
        memory.recordUnanswered(older, connectsMade: 4)

        #expect(memory.plan(for: "a", probePorts: ports).ports == afterAnswer)
        #expect(afterAnswer.first == 22)
    }

    @Test("entries are kept per network: what one network's scans learn and try doesn't move another's")
    func entriesArePerNetwork() {
        let memory = AnsweringPortMemory()
        let ports: [UInt16] = [80, 443, 22, 40000]
        memory.remember(443, connectMs: 5, for: "a", network: "A")
        let onB = memory.plan(for: "a", network: "B", probePorts: ports)
        memory.recordUnanswered(onB, connectsMade: 1)

        #expect(onB.ports == ports)
        #expect(memory.plan(for: "a", network: "B", probePorts: ports).ports.first == 443)
        #expect(memory.plan(for: "a", network: "A", probePorts: ports).ports.first == 443)
        #expect(memory.answer(for: "a", network: "B") == nil)
    }

    @Test(
        "random scans of two networks, one connect each: a one-port device is found within four scans that ask it, within two once it was found",
        arguments: [1, 2, 3, 4, 5, 6, 7, 8] as [UInt64]
    )
    func randomScansOfTwoNetworksKeepTheBounds(seed: UInt64) {
        // The same address on two networks. On A it answers only on 443. On B it answers
        // only on 8080, which the probing of unlisted hosts found once and no rotation has.
        let memory = AnsweringPortMemory()
        let ports: [UInt16] = [80, 443, 22, 40000]
        let truePort: [String: UInt16] = ["A": 443, "B": 8080]
        memory.remember(8080, connectMs: 5, for: "a", network: "B")
        var everFound: Set = ["B"]
        var missesInARow: [String: Int] = [:]
        var random = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        func next() -> UInt64 {
            random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return random >> 33
        }
        for _ in 0..<4000 {
            let network = next().isMultiple(of: 2) ? "A" : "B"
            let answering = !next().isMultiple(of: 3)
            let plan = memory.plan(for: "a", network: network, probePorts: ports)
            guard answering else {
                // A scan the device is silent in: one connect, no answer.
                memory.recordUnanswered(plan, connectsMade: 1)
                missesInARow[network] = 0
                continue
            }
            if plan.ports[0] == truePort[network] {
                memory.remember(plan.ports[0], connectMs: 5, for: "a", network: network)
                everFound.insert(network)
                missesInARow[network] = 0
            } else {
                memory.recordUnanswered(plan, connectsMade: 1)
                missesInARow[network, default: 0] += 1
                #expect(missesInARow[network, default: 0] <= (everFound.contains(network) ? 1 : 3))
            }
        }

        #expect(everFound == ["A", "B"])
    }

    // MARK: - Helpers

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

/// The ports connects were made on, in order.
private actor PortLog {
    private(set) var ports: [UInt16] = []

    func record(_ port: UInt16) {
        ports.append(port)
    }
}

private actor Flag {
    private(set) var isOn = false

    func set(_ value: Bool) {
        isOn = value
    }
}
