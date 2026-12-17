import Foundation
@testable import NetworkScanKit
import Testing

/// Which ports a listed device is asked on, scan after scan, when a scan has time for one
/// turn per device (#728, review rounds 9 to 11). Fake connects only.
@Suite("TCPProbeScanPhase port schedule across scans (#728)")
struct TCPProbePortScheduleTests {
    /// What happens between two scans that list the devices under test.
    enum Between: Sendable {
        /// Another network is scanned: other addresses, all silent.
        case otherNetwork
        /// The same network is scanned and the devices are not listed.
        case devicesNotListed
        /// Nothing; one silent device listed before them is gone on every scan.
        case listShrinks
    }

    @Test(
        "two devices that answer only on 443 are both found within four scans that list them",
        arguments: [Between.otherNetwork, .devicesNotListed, .listShrinks]
    )
    func laterPortOnlyDevicesAreFoundWhateverHappensBetweenScans(between: Between) async {
        let memory = AnsweringPortMemory()
        let devices = ["10.77.7.7", "10.77.7.8"]
        var foundBy: [String: Int] = [:]
        for scan in 0..<4 {
            let before = between == .listShrinks ? (0..<(4 - scan)).map { "10.77.1.\($0 + 1)" } : []
            let found = await Self.scan(before + devices + Self.crowd, memory: memory) { ip, port in
                devices.contains(ip) && port == 443
            }
            for ip in found where foundBy[ip] == nil {
                foundBy[ip] = scan
            }
            switch between {
            case .otherNetwork:
                _ = await Self.scan((0..<30).map { "172.16.0.\($0 + 1)" }, memory: memory) { _, _ in false }
            case .devicesNotListed:
                _ = await Self.scan(Self.crowd, memory: memory) { _, _ in false }
            case .listShrinks:
                break
            }
        }

        #expect(foundBy.keys.sorted() == devices)
    }

    @Test("the only device answering, on another port than the one remembered for it, is found within three scans and on every scan after")
    func staleRememberedPortDoesNotHideTheOnlyResponder() async {
        let memory = AnsweringPortMemory()
        memory.remember(22, connectMs: 5, for: "10.77.7.7")
        var found: [Bool] = []
        for _ in 0..<12 {
            let answered = await Self.scan(["10.77.7.7"] + Self.crowd, memory: memory) { ip, port in
                ip == "10.77.7.7" && port == 443
            }
            found.append(answered == ["10.77.7.7"])
        }

        let firstFind = found.firstIndex(of: true)
        #expect(firstFind != nil)
        if let firstFind {
            #expect(firstFind < 3)
            #expect(found[firstFind...].allSatisfy { $0 })
        }
    }

    @Test("a remembered device is found on the first scan after the network comes back", arguments: [1, 2, 3, 6])
    func rememberedDeviceReturnsAfterAnOutage(silentScans: Int) async {
        let memory = AnsweringPortMemory()
        memory.remember(443, connectMs: 5, for: "10.77.7.7")
        let listed = ["10.77.7.7"] + Self.crowd
        for _ in 0..<silentScans {
            _ = await Self.scan(listed, memory: memory) { _, _ in false }
        }

        let found = await Self.scan(listed, memory: memory) { ip, port in ip == "10.77.7.7" && port == 443 }

        #expect(found == ["10.77.7.7"])
    }

    @Test("two scans in which another listed device answers and a remembered device doesn't: its port is still remembered")
    func missesWhileAnotherDeviceAnswersKeepTheRememberedPort() async {
        let memory = AnsweringPortMemory()
        memory.remember(443, connectMs: 5, for: "10.77.7.7")
        let listed = ["10.77.7.7", "10.77.8.8"] + Self.crowd

        for _ in 0..<2 {
            _ = await Self.scan(listed, memory: memory) { ip, _ in ip == "10.77.8.8" }
        }

        #expect(memory.answer(for: "10.77.7.7")?.port == 443)
    }

    @Test("a silent remembered device is asked on its remembered port first on every scan, then on one other port, a different one each scan")
    func silentRememberedDeviceIsAskedOnItsPortAndOneMore() async {
        let memory = AnsweringPortMemory()
        memory.remember(443, connectMs: 5, for: "10.77.7.7")
        let listed = ["10.77.7.7"] + Self.crowd
        var asked: [[UInt16]] = []
        for _ in 0..<4 {
            let log = PortLog()
            _ = await Self.scan(listed, memory: memory, log: log) { _, _ in false }
            await asked.append(log.ports(for: "10.77.7.7"))
        }

        // 443, then the three other probe ports in turn (the fourth is picked at launch).
        #expect(asked.map(\.first) == [443, 443, 443, 443])
        #expect(asked.map(\.count) == [2, 2, 2, 2])
        #expect(Set(asked.prefix(3).compactMap(\.last)).count == 3)
        #expect(asked[3].last == asked[0].last)
        #expect(memory.answer(for: "10.77.7.7")?.port == 443)
    }

    @Test(
        "scans given no network share entries by address: the same address on another port is found within three scans, the first one back at once",
        arguments: [false, true]
    )
    func sameAddressOnAnotherNetworkIsFoundWithinNineScans(anotherDeviceAnswers: Bool) async {
        // Network A: 10.77.7.7 answers only on 443. Network B has the same addresses, and
        // its 10.77.7.7 answers only on 22. The scans say nothing of which network they are
        // of, and B is scanned until the device is found before A is scanned again.
        let memory = AnsweringPortMemory()
        memory.remember(443, connectMs: 5, for: "10.77.7.7")
        let listed = ["10.77.7.7", "10.77.8.8"] + Self.crowd
        func scansUntilFound(on port: UInt16) async -> Int? {
            for scan in 1...9 {
                let found = await Self.scan(listed, memory: memory) { ip, asked in
                    ip == "10.77.7.7" ? asked == port : anotherDeviceAnswers && ip == "10.77.8.8"
                }
                if found.contains("10.77.7.7") { return scan }
            }
            return nil
        }

        let onNetworkB = await scansUntilFound(on: 22)
        let backOnNetworkA = await scansUntilFound(on: 443)

        #expect((onNetworkB ?? 9) <= 3)
        #expect(backOnNetworkA == 1)
    }

    // MARK: - Review round 10

    @Test("after two silent scans, a device remembered on 8080 is found on every scan it answers again, with another listed device answering")
    func rememberedPortOutsideTheRotationSurvivesAnOutage() async {
        let memory = AnsweringPortMemory()
        memory.remember(8080, connectMs: 5, for: "10.77.7.7")
        let listed = ["10.77.7.7", "10.77.8.8"] + Self.crowd
        for _ in 0..<2 {
            _ = await Self.scan(listed, memory: memory) { _, _ in false }
        }

        var found: [Bool] = []
        for _ in 0..<5 {
            let answered = await Self.scan(listed, memory: memory) { ip, port in
                ip == "10.77.8.8" || (ip == "10.77.7.7" && port == 8080)
            }
            found.append(answered.contains("10.77.7.7"))
        }

        #expect(found.allSatisfy { $0 })
    }

    @Test("networks A and B scanned in turn, one address answering on 443 on A and on 22 on B: found on each within four of its scans, then always")
    func sameAddressOnTwoNetworksScannedInTurn() async {
        let memory = AnsweringPortMemory()
        let listed = ["10.77.7.7"] + Self.crowd
        var foundOnA: [Bool] = []
        var foundOnB: [Bool] = []
        for _ in 0..<7 {
            await foundOnA.append(Self.scan(listed, memory: memory, network: "A") { ip, port in ip == "10.77.7.7" && port == 443 } == ["10.77.7.7"])
            await foundOnB.append(Self.scan(listed, memory: memory, network: "B") { ip, port in ip == "10.77.7.7" && port == 22 } == ["10.77.7.7"])
        }

        for found in [foundOnA, foundOnB] {
            let firstFind = found.firstIndex(of: true)
            #expect(firstFind != nil)
            if let firstFind {
                #expect(firstFind < 4)
                #expect(found[firstFind...].allSatisfy { $0 })
            }
        }
    }

    @Test("networks A and B scanned in turn, an address answering on 443 on A and silent on B: found on A within four of its scans, then always")
    func addressSilentOnTheOtherNetworkIsStillFound() async {
        let memory = AnsweringPortMemory()
        let listed = ["10.77.7.7"] + Self.crowd
        var foundOnA: [Bool] = []
        for _ in 0..<6 {
            await foundOnA.append(Self.scan(listed, memory: memory, network: "A") { ip, port in ip == "10.77.7.7" && port == 443 } == ["10.77.7.7"])
            _ = await Self.scan(listed, memory: memory, network: "B") { _, _ in false }
        }

        let firstFind = foundOnA.firstIndex(of: true)
        #expect(firstFind != nil)
        if let firstFind {
            #expect(firstFind < 4)
            #expect(foundOnA[firstFind...].allSatisfy { $0 })
        }
    }

    @Test("two scans that started before a device's new port was learned, and miss it afterwards, don't undo what the newer scan learned")
    func olderScansFinishingLateDoNotUndoANewerAnswer() async {
        let memory = AnsweringPortMemory()
        let listed = ["10.77.7.7", "10.77.8.8"]
        let gate = ScanGate()
        // The two older scans: the neighbour answers; the device's first connect is held on
        // the gate and then gets no answer, like every other connect to it.
        let older = (0..<2).map { _ in
            Task {
                let held = HeldOnce()
                let phase = TCPProbeScanPhase(budget: Self.budget, answeringPorts: memory) { ip, _, _, _ in
                    guard ip == "10.77.7.7" else { return 5 }
                    if await held.first() {
                        await gate.wait()
                    }
                    return nil
                }
                await Self.run(phase, listed: listed)
            }
        }
        let olderAreWaiting = await gate.waitUntilWaiting(2)

        // The newer scan finds the device on 22 while they wait.
        let newer = TCPProbeScanPhase(budget: Self.budget, answeringPorts: memory) { ip, port, _, _ in
            ip == "10.77.8.8" || port == 22 ? 5 : nil
        }
        await Self.run(newer, listed: listed)
        await gate.open()
        for scan in older {
            await scan.value
        }

        let log = PortLog()
        let found = await Self.scan(listed + Self.crowd, memory: memory, log: log) { ip, port in ip == "10.77.7.7" && port == 22 }
        #expect(olderAreWaiting)
        #expect(found == ["10.77.7.7"])
        #expect(await log.ports(for: "10.77.7.7").first == 22)
    }

    // MARK: - Helpers

    private static var budget: ConnectionBudget {
        ConnectionBudget(limit: 15, appliesThermalLimit: false)
    }

    /// Twenty listed devices that never answer.
    private static let crowd = (0..<20).map { "10.77.0.\($0 + 1)" }

    /// One scan of `listed` with time for one turn per device (see `OneTurnScan`). The
    /// addresses found, sorted.
    private static func scan(
        _ listed: [String],
        memory: AnsweringPortMemory,
        network: String? = nil,
        log: PortLog? = nil,
        answers: @escaping @Sendable (String, UInt16) -> Bool
    ) async -> [String] {
        let phase = TCPProbeScanPhase(
            maxConcurrentHosts: 10,
            timing: .init(discovery: .milliseconds(300), listedDevicePorts: .milliseconds(800)),
            budget: ConnectionBudget(limit: 15, appliesThermalLimit: false),
            answeringPorts: memory
        ) { ip, port, timeout, _ in
            await log?.record(ip, port)
            if answers(ip, port) { return 5 }
            try? await Task.sleep(for: timeout)
            return nil
        }
        return await run(phase, listed: listed, network: network)
    }

    /// Runs `phase` on `listed`, all listed by an earlier phase; the addresses found, sorted.
    @discardableResult
    private static func run(_ phase: TCPProbeScanPhase, listed: [String], network: String? = nil) async -> [String] {
        let accumulator = ScanAccumulator()
        for ip in listed {
            await accumulator.upsert(
                DiscoveredDevice(ipAddress: ip, hostname: nil, vendor: nil, macAddress: nil, latency: nil, discoveredAt: Date(), source: .local),
                confirmsPresence: false
            )
        }
        let context = ScanContext(hosts: listed, subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: nil, networkID: network)
        await phase.execute(context: context, accumulator: accumulator) { _ in }
        return await accumulator.snapshot().filter { !$0.isCached && $0.latency == 5 }.map(\.ipAddress).sorted()
    }
}

@Suite("TCPProbeScanPhase latency refinement cutoff (#728)")
struct TCPProbeRefinementCutoffTests {
    @Test("a second reading still waiting for a connection slot when the refinement time ends is not made")
    func readingWaitingForASlotAtTheCutoffIsNotMade() async {
        // One connection slot, two devices. Connects 1-4 find the two ports and take the two
        // first readings at once. Connect 5, a second reading, holds the slot for 1.5 s, past
        // the 1 s of refinement; the other device's second reading waits for the slot.
        let connects = ConnectCounter()
        let phase = TCPProbeScanPhase(
            maxConcurrentHosts: 2,
            timing: .init(latencyRefinement: .seconds(1)),
            budget: ConnectionBudget(limit: 1, appliesThermalLimit: false)
        ) { _, _, _, _ in
            if await connects.next() == 5 {
                try? await Task.sleep(for: .milliseconds(1500))
            }
            return 5
        }
        let accumulator = ScanAccumulator()
        let listed = ["10.1.0.1", "10.1.0.2"]
        for ip in listed {
            await accumulator.upsert(
                DiscoveredDevice(ipAddress: ip, hostname: nil, vendor: nil, macAddress: nil, latency: nil, discoveredAt: Date(), source: .local),
                confirmsPresence: false
            )
        }
        let context = ScanContext(hosts: listed, subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: nil)

        await phase.execute(context: context, accumulator: accumulator) { _ in }

        #expect(await connects.count == 5)
        #expect(await accumulator.snapshot().allSatisfy { $0.latency == 5 })
    }
}

/// The first port each address was connected to.
private actor PortLog {
    private var asked: [String: [UInt16]] = [:]

    func record(_ ip: String, _ port: UInt16) {
        asked[ip, default: []].append(port)
    }

    func ports(for ip: String) -> [UInt16] {
        asked[ip] ?? []
    }
}

/// True the first time it is asked.
private actor HeldOnce {
    private var asked = false

    func first() -> Bool {
        defer { asked = true }
        return !asked
    }
}

private actor ConnectCounter {
    private(set) var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}
