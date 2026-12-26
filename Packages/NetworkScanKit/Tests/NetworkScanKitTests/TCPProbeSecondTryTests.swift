import Foundation
import Synchronization
import Testing
@testable import NetworkScanKit

/// Every device shares one timeout, and fast answers shrink it to 100 ms. A listed device whose
/// first try was that short is tried once more, last in the phase (#801).
/// Fake connects answer at once: a device that needs longer than its timeout doesn't answer.
@Suite("TCPProbeScanPhase second tries (#801)")
struct TCPProbeSecondTryTests {
    /// What has to happen before the slow device is tried, or it still gets the first 500 ms.
    enum Trigger: CaseIterable {
        case sweepAnsweredFirst
        case moreThanFortyListed
        case fewAtOnce
    }

    private static let slow = "10.0.1.1"

    // MARK: - Found

    @Test("a listed device that answers in 300 ms gets a latency after fast answers", arguments: Trigger.allCases)
    func slowDeviceIsFound(_ trigger: Trigger) async {
        let fast = Self.fast(trigger == .moreThanFortyListed ? 44 : 30)
        let network = FakeNetwork(fast: fast, others: [Self.slow: 300])
        let accumulator = await Self.accumulator(listing: trigger == .sweepAnsweredFirst ? [Self.slow] : fast + [Self.slow])

        await network.run(hosts: fast + [Self.slow], accumulator: accumulator, maxConcurrentHosts: trigger == .fewAtOnce ? 4 : 40)

        #expect(network.tries(of: Self.slow).first == .milliseconds(100))
        let device = await accumulator.device(Self.slow)
        #expect(device?.latency == 300)
        #expect(device?.isCached == false)
    }

    @Test("on a slow network, a listed device that answers in 700 ms gets a latency on its first try")
    func slowNetworkKeepsItsLongerTimeout() async {
        // The sweep's answers take 700 ms, so the shared timeout is above 500 ms.
        let others = Self.fast(5)
        let network = FakeNetwork(fast: others, fastLatency: 700, others: [Self.slow: 700])
        let accumulator = await Self.accumulator(listing: [Self.slow])

        await network.run(hosts: others + [Self.slow], accumulator: accumulator)

        #expect(network.tries(of: Self.slow).first ?? .zero > .milliseconds(500))
        let device = await accumulator.device(Self.slow)
        #expect(device?.latency == 700)
        #expect(device?.isCached == false)
    }

    @Test("a ping reading replaces one from a second try")
    func pingReplacesASecondTry() async {
        let fast = Self.fast(30)
        let network = FakeNetwork(fast: fast, others: [Self.slow: 300])
        let accumulator = await Self.accumulator(listing: [Self.slow])
        await network.run(hosts: fast + [Self.slow], accumulator: accumulator)
        #expect(await accumulator.device(Self.slow)?.latency == 300)

        await accumulator.setLatency(ip: Self.slow, value: 8, source: .icmp)

        #expect(await accumulator.device(Self.slow)?.latency == 8)
    }

    // MARK: - Who isn't tried again

    @Test("a silent device that got a latency before the second tries start isn't tried again")
    func deviceAnsweredMeanwhileIsNotTriedAgain() async {
        let fast = Self.fast(30)
        let accumulator = await Self.accumulator(listing: [Self.slow])
        // The sweep's devices are only read again after every first try.
        let network = FakeNetwork(fast: fast, others: [:]) { ip, _ in
            if ip != Self.slow {
                await accumulator.setLatency(ip: Self.slow, value: 12, source: .tcpHandshake)
            }
        }

        await network.run(hosts: fast + [Self.slow], accumulator: accumulator)

        #expect(network.tries(of: Self.slow) == [.milliseconds(100)])
        #expect(await accumulator.device(Self.slow)?.latency == 12)
    }

    @Test("a silent device whose first try was 500 ms or more isn't tried again")
    func longFirstTryIsNotRepeated() async {
        let others = Self.fast(5)
        let network = FakeNetwork(fast: others, fastLatency: 700, others: [:])
        let accumulator = await Self.accumulator(listing: [Self.slow])

        await network.run(hosts: others + [Self.slow], accumulator: accumulator)

        #expect(network.tries(of: Self.slow).count == 1)
        #expect(network.tries(of: Self.slow).first ?? .zero >= .milliseconds(500))
    }

    @Test("when nobody answers there are no second tries")
    func silentNetworkIsTriedOnce() async {
        let silent = Self.fast(60)
        let network = FakeNetwork(fast: [], others: [:])
        let accumulator = await Self.accumulator(listing: silent)

        await network.run(hosts: silent, accumulator: accumulator)

        #expect(silent.allSatisfy { network.tries(of: $0) == [.milliseconds(500)] })
    }

    // MARK: - Order, timeout and cancelling

    @Test("second tries start after the last latency reading, and their answers don't change their timeout")
    func secondTriesComeLast() async {
        // One at a time: a 450 ms answer that fed the shared timeout would lift it above 500 ms.
        let fast = Self.fast(30), slow = (1...3).map { "10.0.1.\($0)" }
        let network = FakeNetwork(fast: fast, others: Dictionary(uniqueKeysWithValues: slow.map { ($0, 450) }))
        let accumulator = await Self.accumulator(listing: fast + slow)

        await network.run(hosts: fast + slow, accumulator: accumulator, maxConcurrentHosts: 1)

        for ip in slow {
            #expect(network.tries(of: ip) == [.milliseconds(100), .milliseconds(500)])
        }
        let asked = network.asked
        let lastReading = asked.lastIndex { fast.contains($0.ip) }
        let firstSecondTry = asked.firstIndex { slow.contains($0.ip) && $0.timeout == .milliseconds(500) }
        #expect(lastReading ?? .max < firstSecondTry ?? .min)
    }

    @Test("a second try that is cut off leaves the device with no latency and still cached", .timeLimit(.minutes(1)))
    func cutOffSecondTryChangesNothing() async throws {
        let fast = Self.fast(30)
        let accumulator = await Self.accumulator(listing: [Self.slow])
        let (began, begin) = AsyncStream.makeStream(of: Void.self)
        // The answer arrives, but only once the scan has been cancelled.
        let network = FakeNetwork(fast: fast, others: [Self.slow: 300]) { ip, timeout in
            guard ip == Self.slow, timeout >= .milliseconds(500) else { return }
            begin.yield()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let scan = Task {
            await network.run(hosts: fast + [Self.slow], accumulator: accumulator)
            begin.finish()
        }

        var iterator = began.makeAsyncIterator()
        let sawSecondTry: Void? = await iterator.next()
        scan.cancel()
        await scan.value

        try #require(sawSecondTry != nil, "the second try started")
        let device = await accumulator.device(Self.slow)
        #expect(device?.latency == nil)
        #expect(device?.isCached == true)
    }

    // MARK: - Time limit

    @Test("with few devices tried at once, no second try starts once its timeout doesn't fit", .timeLimit(.minutes(1)))
    func timeLimitWithFewAtOnce() async {
        let atOnce = ThermalThrottleMonitor.shared.effectiveLimit(from: 4)
        let fast = Self.fast(30), slow = (1...12).map { "10.0.1.\($0)" }
        // Tries may start for 3 s, and the first ones take longer than that.
        let network = FakeNetwork(fast: fast, others: Dictionary(uniqueKeysWithValues: slow.map { ($0, 300) })) { ip, timeout in
            if slow.contains(ip), timeout >= .milliseconds(500) {
                try? await Task.sleep(for: .milliseconds(3100))
            }
        }
        let accumulator = await Self.accumulator(listing: slow)

        await network.run(hosts: fast + slow, accumulator: accumulator, maxConcurrentHosts: 4, secondTriesBudget: .milliseconds(3500))

        await Self.expectSecondTries([.milliseconds(100), .milliseconds(500)], count: atOnce, of: slow, network, accumulator)
    }

    @Test("when the shared timeout has grown to 1 s, a second try starts only if 1 s still fits", .timeLimit(.minutes(1)))
    func timeLimitWithALongTimeout() async {
        let atOnce = ThermalThrottleMonitor.shared.effectiveLimit(from: 16)
        let late = (1...3).map { "10.0.2.\($0)" }, fast = Self.fast(30), slow = (1...20).map { "10.0.1.\($0)" }
        let lateConnects = Counter(), slowConnects = Counter()
        let accumulator = await Self.accumulator(listing: late + fast + slow)
        // The late devices start with 500 ms. They answer last: once every slow one has had its
        // 100 ms and every fast answer is saved, so nothing shrinks the timeout again.
        let network = FakeNetwork(fast: fast, others: Dictionary(uniqueKeysWithValues: late.map { ($0, 490) })) { ip, timeout in
            if late.contains(ip) {
                _ = await lateConnects.increment()
                _ = await eventually {
                    let silent = await Set(accumulator.ipsWithoutLatency())
                    return await slowConnects.value >= slow.count * 4 && silent.isDisjoint(with: fast)
                }
            } else if fast.contains(ip) {
                _ = await eventually { await lateConnects.value >= late.count * 4 }
            } else if timeout < .milliseconds(500) {
                _ = await slowConnects.increment()
            } else {
                // Tries may start for 3 s, and the first ones take longer than that.
                try? await Task.sleep(for: .milliseconds(3100))
            }
        }

        await network.run(hosts: late + fast + slow, accumulator: accumulator, maxConcurrentHosts: 16, secondTriesBudget: .seconds(4))

        await Self.expectSecondTries([.milliseconds(100), .seconds(1)], count: atOnce, of: slow, network, accumulator)
    }

    @Test(
        "when every connection slot is taken, the phase still ends and the devices stay as they were",
        .timeLimit(.minutes(1)), arguments: [false, true]
    )
    func timeLimitWithNoFreeSlot(freedTooLate: Bool) async {
        // One slot in all. Another task lines up for it during the last latency reading.
        let slots = ConnectionBudget(limit: 1)
        let holder = SlotHolder(budget: slots)
        let readings = Counter()
        let fast = Self.fast(3), slow = (1...3).map { "10.0.1.\($0)" }
        let network = FakeNetwork(fast: fast, others: Dictionary(uniqueKeysWithValues: slow.map { ($0, 300) })) { ip, _ in
            if fast.contains(ip), await readings.increment() == fast.count * 3 {
                await holder.lineUp()
            }
        }
        let accumulator = await Self.accumulator(listing: slow)
        let ended = Counter()
        let scan = Task {
            await network.run(hosts: fast + slow, accumulator: accumulator, budget: slots, secondTriesBudget: .milliseconds(1500))
            _ = await ended.increment()
        }

        if freedTooLate {
            // Tries may start for 1 s. The slot comes free after that, and before the 1.5 s are up.
            let secondTriesWait = await eventually {
                let isHolding = await holder.isHolding
                let waiting = await slots.waitingCount
                return isHolding && waiting > 0
            }
            #expect(secondTriesWait)
            try? await Task.sleep(for: .milliseconds(1050))
            await holder.letGo()
        }
        let endedInTime = await eventually { await ended.value == 1 }
        let slotStillHeld = await holder.isHolding
        scan.cancel()
        await holder.letGo()
        await scan.value

        #expect(endedInTime, "the phase kept waiting for a connection slot")
        #expect(slotStillHeld != freedTooLate)
        for ip in slow {
            await Self.expectUntouched(ip, network, accumulator)
        }
    }

    // MARK: - Helpers

    /// `count` of the devices had a second try, whichever they are, and the others are untouched.
    private static func expectSecondTries(
        _ timeouts: [Duration], count: Int, of ips: [String], _ network: FakeNetwork, _ accumulator: ScanAccumulator
    ) async {
        let triedAgain = ips.filter { network.tries(of: $0).count > 1 }
        #expect(triedAgain.count == count)
        #expect(triedAgain.allSatisfy { network.tries(of: $0) == timeouts })
        for ip in ips where !triedAgain.contains(ip) {
            await expectUntouched(ip, network, accumulator)
        }
    }

    /// The device had its first try only, and is as the first try left it.
    private static func expectUntouched(_ ip: String, _ network: FakeNetwork, _ accumulator: ScanAccumulator) async {
        #expect(network.tries(of: ip) == [.milliseconds(100)])
        let device = await accumulator.device(ip)
        #expect(device?.latency == nil)
        #expect(device?.isCached == true)
    }

    private static func fast(_ count: Int) -> [String] {
        (1...count).map { "10.0.0.\($0)" }
    }

    /// Devices an earlier phase listed without a latency, none of them confirmed.
    private static func accumulator(listing ips: [String]) async -> ScanAccumulator {
        let accumulator = ScanAccumulator()
        for ip in ips {
            let device = DiscoveredDevice(
                ipAddress: ip, hostname: nil, vendor: nil, macAddress: nil, latency: nil, discoveredAt: Date(), source: .local
            )
            await accumulator.upsert(device, confirmsPresence: false)
        }
        return accumulator
    }
}

private extension ScanAccumulator {
    func device(_ ip: String) -> DiscoveredDevice? {
        snapshot().first { $0.ipAddress == ip }
    }
}

/// Devices that answer on every port after a fixed time. No sockets, and no waiting.
private final class FakeNetwork: Sendable {
    private let latencies: [String: Double]
    private let beforeAnswer: @Sendable (_ ip: String, _ timeout: Duration) async -> Void
    private let log = Mutex<[(ip: String, timeout: Duration)]>([])

    init(
        fast: [String],
        fastLatency: Double = 5,
        others: [String: Double],
        beforeAnswer: @escaping @Sendable (_ ip: String, _ timeout: Duration) async -> Void = { _, _ in }
    ) {
        latencies = Dictionary(uniqueKeysWithValues: fast.map { ($0, fastLatency) }).merging(others) { $1 }
        self.beforeAnswer = beforeAnswer
    }

    /// Every connect to a listed device or in the latency pass, in order. The sweep's aren't here.
    var asked: [(ip: String, timeout: Duration)] { log.withLock { $0 } }

    /// The timeout of each try of a device that never answered in the latency pass: four ports a try.
    func tries(of ip: String) -> [Duration] {
        let timeouts = asked.filter { $0.ip == ip }.map(\.timeout)
        return stride(from: 0, to: timeouts.count, by: 4).map { timeouts[$0] }
    }

    func run(
        hosts: [String],
        accumulator: ScanAccumulator,
        maxConcurrentHosts: Int = 40,
        budget: ConnectionBudget = ConnectionBudget(limit: 60),
        secondTriesBudget: Duration = .milliseconds(4500)
    ) async {
        let phase = TCPProbeScanPhase(
            maxConcurrentHosts: maxConcurrentHosts,
            secondTriesBudget: secondTriesBudget,
            budget: budget,
            sweepConnect: { ip, _, timeout, _ in self.answer(ip, within: timeout).map { .reachable(latency: $0) } ?? .timeout },
            timedConnect: { ip, _, timeout, _ in
                self.log.withLock { $0.append((ip, timeout)) }
                await self.beforeAnswer(ip, timeout)
                return self.answer(ip, within: timeout)
            }
        )
        let context = ScanContext(hosts: hosts, subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: nil)
        await phase.execute(context: context, accumulator: accumulator) { _ in }
    }

    private func answer(_ ip: String, within timeout: Duration) -> Double? {
        latencies[ip].flatMap { .milliseconds($0) <= timeout ? $0 : nil }
    }
}
