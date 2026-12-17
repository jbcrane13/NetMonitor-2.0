import Foundation
@testable import NetworkScanKit
import Testing

/// Which port a listed device is asked on, scan after scan, when a scan has time for one
/// connect per device (#728, review round 9). Fake connects only; nothing leaves the machine.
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

    @Test("the only device answering, on another port than the one remembered for it, is found within nine scans and on every scan after")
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
            #expect(firstFind < 9)
            #expect(found[firstFind...].allSatisfy { $0 })
        }
    }

    @Test("a remembered device is found within two scans of the network coming back", arguments: [1, 2, 3, 6])
    func rememberedDeviceReturnsAfterAnOutage(silentScans: Int) async {
        let memory = AnsweringPortMemory()
        memory.remember(443, connectMs: 5, for: "10.77.7.7")
        let listed = ["10.77.7.7"] + Self.crowd
        for _ in 0..<silentScans {
            _ = await Self.scan(listed, memory: memory) { _, _ in false }
        }

        var found: [Bool] = []
        for _ in 0..<2 {
            await found.append(Self.scan(listed, memory: memory) { ip, port in ip == "10.77.7.7" && port == 443 } == ["10.77.7.7"])
        }

        #expect(found.contains(true))
    }

    @Test("two scans in which other devices answer and a remembered device doesn't: its port is forgotten after the second, not the first")
    func twoMissesAmongAnswersForgetTheRememberedPort() async {
        let memory = AnsweringPortMemory()
        memory.remember(443, connectMs: 5, for: "10.77.7.7")
        let listed = ["10.77.7.7", "10.77.8.8"] + Self.crowd

        _ = await Self.scan(listed, memory: memory) { ip, _ in ip == "10.77.8.8" }
        #expect(memory.schedule(for: "10.77.7.7").answer?.port == 443)
        _ = await Self.scan(listed, memory: memory) { ip, _ in ip == "10.77.8.8" }

        #expect(memory.schedule(for: "10.77.7.7").answer == nil)
    }

    @Test("after two scans in which nothing answered, a remembered device is asked on another port first, then on the remembered one again")
    func afterTwoSilentScansAnAlternativeIsTriedFirst() async {
        let memory = AnsweringPortMemory()
        memory.remember(443, connectMs: 5, for: "10.77.7.7")
        let listed = ["10.77.7.7"] + Self.crowd
        var firstPorts: [UInt16] = []
        for _ in 0..<4 {
            let log = PortLog()
            _ = await Self.scan(listed, memory: memory, log: log) { _, _ in false }
            await firstPorts.append(log.firstPort(for: "10.77.7.7") ?? 0)
        }

        #expect(firstPorts[0] == 443)
        #expect(firstPorts[1] == 443)
        #expect(firstPorts[2] != 443)
        #expect(firstPorts[3] == 443)
        #expect(memory.schedule(for: "10.77.7.7").answer?.port == 443)
    }

    @Test(
        "memory is by address, not network: the same address on another network and port is found within nine scans, as is the first one back",
        arguments: [false, true]
    )
    func sameAddressOnAnotherNetworkIsFoundWithinNineScans(anotherDeviceAnswers: Bool) async {
        // Network A: 10.77.7.7 answers only on 443. Network B has the same addresses, and
        // its 10.77.7.7 answers only on 22. Nothing tells the phase which network it is on.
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

        #expect(onNetworkB != nil)
        #expect(backOnNetworkA != nil)
        // With other devices answering, two misses drop the wrong port and the rotation's
        // four ports follow: six scans at most.
        if anotherDeviceAnswers {
            #expect((onNetworkB ?? 9) <= 6)
            #expect((backOnNetworkA ?? 9) <= 6)
        }
    }

    // MARK: - Helpers

    /// Twenty listed devices that never answer.
    private static let crowd = (0..<20).map { "10.77.0.\($0 + 1)" }

    /// One scan of `listed` with time for one connect per device: 15 slots, 10 devices at a
    /// time, 300 ms, and a connect that isn't answered runs to its 500 ms timeout. The
    /// addresses found, sorted.
    private static func scan(
        _ listed: [String],
        memory: AnsweringPortMemory,
        log: PortLog? = nil,
        answers: @escaping @Sendable (String, UInt16) -> Bool
    ) async -> [String] {
        let phase = TCPProbeScanPhase(
            maxConcurrentHosts: 10,
            timing: .init(discovery: .milliseconds(300), listedDevicePorts: .milliseconds(300)),
            budget: ConnectionBudget(limit: 15, appliesThermalLimit: false),
            answeringPorts: memory
        ) { ip, port, timeout, _ in
            await log?.record(ip, port)
            if answers(ip, port) { return 5 }
            try? await Task.sleep(for: timeout)
            return nil
        }
        let accumulator = ScanAccumulator()
        for ip in listed {
            await accumulator.upsert(
                DiscoveredDevice(ipAddress: ip, hostname: nil, vendor: nil, macAddress: nil, latency: nil, discoveredAt: Date(), source: .local),
                confirmsPresence: false
            )
        }
        let context = ScanContext(hosts: listed, subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: nil)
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
    private var first: [String: UInt16] = [:]

    func record(_ ip: String, _ port: UInt16) {
        if first[ip] == nil {
            first[ip] = port
        }
    }

    func firstPort(for ip: String) -> UInt16? {
        first[ip]
    }
}

private actor ConnectCounter {
    private(set) var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}
