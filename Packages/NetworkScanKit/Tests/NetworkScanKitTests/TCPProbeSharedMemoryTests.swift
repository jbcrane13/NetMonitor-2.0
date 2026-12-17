import Foundation
import Testing
@testable import NetworkScanKit

/// Review round 11 on #739. Nothing tells the port memory which network a scan is of: the
/// scan's network ID can be nil, and two networks can have the same one. So these run
/// scans of two networks against one entry, with time for one turn per device.
@Suite("TCPProbeScanPhase remembered ports shared between networks (#728)")
struct TCPProbeSharedMemoryTests {
    private static let target = "10.77.7.7"
    private static let listed = [target] + OneTurnScan.crowd

    @Test(
        "A and B scanned in turn under one network ID, the address answering on 443 on A and 22 on B: found on B within three scans, on A always",
        arguments: [nil, "same-id"] as [String?]
    )
    func rememberedOnOneNetworkAnsweringOnAnotherPortOnTheOther(network: String?) async {
        let memory = AnsweringPortMemory()
        memory.remember(443, connectMs: 5, for: Self.target, network: network)
        var foundOnA: [Bool] = []
        var foundOnB: [Bool] = []

        for _ in 0..<6 {
            await foundOnA.append(OneTurnScan.scan(Self.listed, memory: memory, network: network) { ip, port in
                ip == Self.target && port == 443
            } == [Self.target])
            await foundOnB.append(OneTurnScan.scan(Self.listed, memory: memory, network: network) { ip, port in
                ip == Self.target && port == 22
            } == [Self.target])
        }

        #expect(foundOnA == Array(repeating: true, count: 6))
        #expect(foundOnB.prefix(3).contains(true))
        #expect(foundOnB.drop { !$0 }.allSatisfy { $0 })
    }

    @Test(
        "A and B scanned in turn under one network ID, an address never heard from answering on 443 on A and silent on B: found on A, then always",
        arguments: [nil, "same-id"] as [String?]
    )
    func neverHeardFromAndSilentOnTheOtherNetwork(network: String?) async {
        // The address is first in the list, so in step with B's scans A's would see only 80
        // and 22. The memory's extra steps take the rotation out of step.
        let memory = AnsweringPortMemory(chance: .seeded(11))
        var foundOnA: [Bool] = []

        for _ in 0..<24 where foundOnA.count { $0 } < 3 {
            await foundOnA.append(OneTurnScan.scan(Self.listed, memory: memory, network: network) { ip, port in
                ip == Self.target && port == 443
            } == [Self.target])
            _ = await OneTurnScan.scan(Self.listed, memory: memory, network: network) { _, _ in false }
        }

        #expect(foundOnA.contains(true))
        #expect(foundOnA.drop { !$0 }.allSatisfy { $0 })
    }

    @Test("a scan the network changed under keeps nothing: not a listed device's new port, not an unlisted host's")
    func scanNoLongerCurrentChangesNothing() async {
        let memory = AnsweringPortMemory()
        memory.remember(8080, connectMs: 5, for: Self.target)
        let log = FirstPorts()
        // The network changes during this scan: the address is another device now, on 22,
        // and a host that isn't listed answers too. The app drops the scan.
        let found = await OneTurnScan.run(
            OneTurnScan.phase(memory: memory) { ip, port in (ip == Self.target && port == 22) || ip == "10.77.9.9" },
            listed: Self.listed, unlisted: ["10.77.9.9"], isCurrent: { false }
        )
        let afterDroppedScan = [memory.answers(for: Self.target).map(\.port), memory.answers(for: "10.77.9.9").map(\.port)]

        // Back on the first network, where the device answers on 8080 only.
        let back = await OneTurnScan.run(
            OneTurnScan.phase(memory: memory) { ip, port in
                await log.record(ip, port)
                return ip == Self.target && port == 8080
            },
            listed: Self.listed
        )

        #expect(found.contains("10.77.9.9"))
        #expect(afterDroppedScan == [[8080], []])
        #expect(back == [Self.target])
        #expect(await log.first(for: Self.target) == 8080)
    }

    @Test("an older scan's answer, arriving after a newer scan's, doesn't replace it")
    func olderAnswerArrivingLateDoesNotReplaceANewerOne() async {
        let memory = AnsweringPortMemory()
        let gate = ScanGate()
        // The older scan starts first, and the answer to its first connect (to 80) is held.
        let older = OneTurnScan.phase(memory: memory) { _, _ in
            await gate.wait()
            return true
        }
        let olderScan = Task { await OneTurnScan.run(older, listed: [Self.target]) }
        let olderIsWaiting = await gate.waitUntilWaiting(1)

        // The newer scan finds the device on 8080, where the probing of unlisted hosts looks.
        memory.remember(8080, connectMs: 5, for: Self.target)
        await gate.open()
        let olderFound = await olderScan.value

        #expect(olderIsWaiting)
        #expect(olderFound == [Self.target])
        #expect(memory.answers(for: Self.target).map(\.port) == [8080])
    }

    @Test("with more listed devices than a scan has time for, the last one is still asked on some scans")
    func lastListedDeviceIsNotLeftOutForEver() async {
        // Time for about ten of thirty-one devices. The one that answers is last.
        let memory = AnsweringPortMemory(chance: .seeded(3, rotatesList: true))
        let listed = (0..<30).map { "10.77.1.\($0 + 1)" } + [Self.target]
        var scansUntilFound: Int?

        for scan in 1...16 where scansUntilFound == nil {
            let phase = TCPProbeScanPhase(
                maxConcurrentHosts: 10,
                timing: .init(discovery: .milliseconds(300), listedDevicePorts: .milliseconds(300)),
                budget: ConnectionBudget(limit: 15, appliesThermalLimit: false),
                answeringPorts: memory
            ) { ip, _, timeout, _ in
                if ip == Self.target { return 5 }
                try? await Task.sleep(for: timeout)
                return nil
            }
            if await OneTurnScan.run(phase, listed: listed) == [Self.target] {
                scansUntilFound = scan
            }
        }

        #expect(scansUntilFound != nil)
    }
}

private actor FirstPorts {
    private var ports: [String: UInt16] = [:]

    func record(_ ip: String, _ port: UInt16) {
        if ports[ip] == nil {
            ports[ip] = port
        }
    }

    func first(for ip: String) -> UInt16? {
        ports[ip]
    }
}
