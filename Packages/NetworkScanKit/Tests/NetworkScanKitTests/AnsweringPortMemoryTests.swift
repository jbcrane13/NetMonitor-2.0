import Testing
@testable import NetworkScanKit

/// The rules of `AnsweringPortMemory` (#728, review rounds 10 and 11), on the type itself:
/// scans with time for one turn, no phase and no clock.
@Suite("AnsweringPortMemory (#728)")
struct AnsweringPortMemoryTests {
    private static let ports: [UInt16] = [80, 443, 22, 40000]
    private static let seeds: [UInt64] = [1, 2, 3, 4, 5]

    @Test("the only remembered port is kept however often it misses, and every scan tries it first and one more port after it")
    func onlyRememberedPortIsNeverDropped() {
        let memory = AnsweringPortMemory()
        memory.remember(8080, connectMs: 5, for: "a")

        let tried = (0..<6).map { _ in memory.askOneTurn("a", probePorts: Self.ports, answersOn: nil).tried }

        #expect(tried == [[8080, 80], [8080, 443], [8080, 22], [8080, 40000], [8080, 80], [8080, 443]])
        #expect(memory.answers(for: "a").map(\.port) == [8080])
    }

    @Test("a second remembered port that keeps missing is dropped after four scans that tried it; the most recent one never is")
    func staleSecondPortIsDropped() {
        let memory = AnsweringPortMemory()
        memory.remember(443, connectMs: 5, for: "a")
        memory.remember(22, connectMs: 5, for: "a")

        var remembered: [[UInt16]] = []
        for _ in 0..<5 {
            memory.askOneTurn("a", probePorts: Self.ports, answersOn: nil)
            remembered.append(memory.answers(for: "a").map(\.port))
        }

        #expect(remembered == [[22, 443], [22, 443], [22, 443], [22], [22]])
    }

    @Test("a port's misses before another port was first heard don't count against it")
    func missesBeforeANewPortDoNotCount() {
        // Remembered on 8080 from one network; four scans of another, where it answers on
        // 443, miss 8080 before 443 is found.
        let memory = AnsweringPortMemory()
        memory.remember(8080, connectMs: 5, for: "a")
        let found = (0..<6).map { _ in memory.askOneTurn("a", probePorts: Self.ports, answersOn: 443).found }
        let backOnTheFirst = memory.askOneTurn("a", probePorts: Self.ports, answersOn: 8080)

        #expect(found == [false, true, true, true, true, true])
        #expect(backOnTheFirst.found)
        #expect(memory.answers(for: "a").map(\.port) == [8080, 443])
    }

    @Test("a scan that is not committed changes nothing")
    func uncommittedScanChangesNothing() {
        let memory = AnsweringPortMemory()
        memory.remember(8080, connectMs: 5, for: "a")
        let before = memory.beginScan(network: nil).plan(for: "a", probePorts: Self.ports).turns

        let dropped = memory.beginScan(network: nil)
        dropped.record(dropped.plan(for: "a", probePorts: Self.ports), connectsMade: 2, answer: .init(port: 80, connectMs: 5))
        dropped.remember(.init(port: 22, connectMs: 5), for: "b")

        #expect(memory.beginScan(network: nil).plan(for: "a", probePorts: Self.ports).turns == before)
        #expect(memory.answers(for: "a").map(\.port) == [8080])
        #expect(memory.answers(for: "b").isEmpty)
    }

    @Test("what an older scan saw, committed after a newer scan's, changes nothing: neither its answer nor its miss")
    func olderScanCommittedLateIsIgnored() {
        let memory = AnsweringPortMemory()
        let olderHit = memory.beginScan(network: nil)
        let olderMiss = memory.beginScan(network: nil)
        let hitPlan = olderHit.plan(for: "a", probePorts: Self.ports)
        let missPlan = olderMiss.plan(for: "a", probePorts: Self.ports)
        memory.remember(8080, connectMs: 5, for: "a")
        let after = memory.beginScan(network: nil).plan(for: "a", probePorts: Self.ports).turns

        olderHit.record(hitPlan, connectsMade: 1, answer: .init(port: 80, connectMs: 5))
        olderHit.commit()
        olderMiss.record(missPlan, connectsMade: 4, answer: nil)
        olderMiss.commit()

        #expect(memory.answers(for: "a").map(\.port) == [8080])
        #expect(memory.beginScan(network: nil).plan(for: "a", probePorts: Self.ports).turns == after)
    }

    @Test("a newer scan's miss, planned before an older scan's answer was committed, doesn't count against a port it never tried")
    func missFromAnOutOfDatePlanIsIgnored() {
        let memory = AnsweringPortMemory()
        let older = memory.beginScan(network: nil)
        let newer = memory.beginScan(network: nil)
        let newerPlan = newer.plan(for: "a", probePorts: Self.ports)
        older.remember(.init(port: 8080, connectMs: 5), for: "a")
        older.commit()
        let after = memory.beginScan(network: nil).plan(for: "a", probePorts: Self.ports).turns

        newer.record(newerPlan, connectsMade: 4, answer: nil)
        newer.commit()

        #expect(memory.beginScan(network: nil).plan(for: "a", probePorts: Self.ports).turns == after)
    }

    @Test("scans under different network IDs keep separate entries")
    func entriesAreKeptByNetworkID() {
        let memory = AnsweringPortMemory()
        memory.remember(443, connectMs: 5, for: "a", network: "A")
        let onB = memory.askOneTurn("a", network: "B", probePorts: Self.ports, answersOn: nil)

        #expect(onB.tried == [80])
        #expect(memory.askOneTurn("a", network: "B", probePorts: Self.ports, answersOn: nil).tried == [443])
        #expect(memory.askOneTurn("a", network: "A", probePorts: Self.ports, answersOn: nil).tried == [443, 80])
        #expect(memory.answers(for: "a", network: "B").isEmpty)
    }

    @Test("the memory starts again when it is full")
    func memoryIsBounded() {
        let memory = AnsweringPortMemory()
        let fill = memory.beginScan(network: nil)
        for index in 0..<AnsweringPortMemory.capacity {
            fill.remember(.init(port: 80, connectMs: 5), for: "host-\(index)")
        }
        fill.commit()
        memory.remember(443, connectMs: 5, for: "one-more")

        #expect(memory.answers(for: "host-0").isEmpty)
        #expect(memory.answers(for: "one-more").map(\.port) == [443])
    }

    // MARK: - One entry fed by scans of two networks

    /// Every order of scanning networks A and B that repeats within two to six scans.
    private static let orders: [[Character]] = (2...6).flatMap { length in
        (1..<(1 << length) - 1).map { bits in (0..<length).map { bits >> $0 & 1 == 0 ? "A" : "B" } }
    }

    /// 600 one-turn scans in `order`, repeated, against one entry. For each network: the
    /// most scans in a row that missed a device that was answering.
    private static func longestMisses(
        order: [Character], memory: AnsweringPortMemory, portOn: [Character: UInt16], remembered: UInt16?
    ) -> [Character: Int] {
        if let remembered {
            memory.remember(remembered, connectMs: 5, for: "a")
        }
        var missing: [Character: Int] = [:]
        var longest: [Character: Int] = [:]
        for scan in 0..<600 {
            let network = order[scan % order.count]
            let found = memory.askOneTurn("a", probePorts: ports, answersOn: portOn[network]).found
            guard portOn[network] != nil else { continue }
            missing[network] = found ? 0 : missing[network, default: 0] + 1
            longest[network] = max(longest[network, default: 0], missing[network, default: 0])
        }
        return longest
    }

    /// The most scans in a row that missed, over every order and seed.
    private static func worstCase(_ network: Character, portOn: [Character: UInt16], remembered: UInt16?, chance: Bool = true) -> Int {
        var worst = 0
        for order in orders {
            for seed in chance ? seeds : [0] {
                let memory = chance ? AnsweringPortMemory(chance: .seeded(seed)) : AnsweringPortMemory()
                worst = max(worst, longestMisses(order: order, memory: memory, portOn: portOn, remembered: remembered)[network] ?? 0)
            }
        }
        return worst
    }

    @Test("A and B in any order, 443 remembered on A and 22 on B: A is found on every scan; B misses a few scans, then none")
    func twoNetworksTwoPortsInAnyOrder() {
        let ports: [Character: UInt16] = ["A": 443, "B": 22]

        #expect(Self.worstCase("A", portOn: ports, remembered: 443) == 0)
        // The rotation has three other ports, so two misses at most without the extra steps;
        // with them it can step over 22.
        #expect(Self.worstCase("B", portOn: ports, remembered: 443, chance: false) <= 2)
        #expect(Self.worstCase("B", portOn: ports, remembered: 443) <= 9)
    }

    @Test("A and B in any order, 8080 (no probe port) remembered on B and 443 on A: B is found on every scan; A misses a few, then none")
    func portOutsideTheRotationOnOneNetwork() {
        let ports: [Character: UInt16] = ["A": 443, "B": 8080]

        #expect(Self.worstCase("B", portOn: ports, remembered: 8080) == 0)
        #expect(Self.worstCase("A", portOn: ports, remembered: 8080, chance: false) <= 3)
        #expect(Self.worstCase("A", portOn: ports, remembered: 8080) <= 10)
    }

    @Test("A and B in any order, nothing remembered, 443 on A and silent on B: with the extra steps A finds the device; without them it can't")
    func neverHeardFromAndSilentOnTheOther() {
        // In step with B's scans, A's see only 80 and 22: all 300 of them miss.
        #expect(Self.worstCase("A", portOn: ["A": 443], remembered: nil, chance: false) >= 300)
        #expect(Self.worstCase("A", portOn: ["A": 443], remembered: nil) <= 60)
    }

    @Test("one network, nothing remembered: a one-port device is found within sixteen scans", arguments: Self.seeds)
    func oneNetworkColdStart(seed: UInt64) {
        let worst = Self.ports.map { port in
            Self.longestMisses(order: ["A"], memory: AnsweringPortMemory(chance: .seeded(seed)), portOn: ["A": port], remembered: nil)["A"] ?? 0
        }

        #expect((worst.max() ?? 99) <= 16)
    }

    @Test("one network, nothing remembered, no extra steps: found within four scans")
    func oneNetworkColdStartWithoutExtraSteps() {
        let memory = AnsweringPortMemory()

        let found = (0..<4).map { _ in memory.askOneTurn("a", probePorts: Self.ports, answersOn: 40000).found }

        #expect(found == [false, false, false, true])
    }
}
