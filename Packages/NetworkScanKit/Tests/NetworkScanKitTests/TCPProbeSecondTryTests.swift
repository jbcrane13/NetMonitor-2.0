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

    private enum Moment {
        case lastReading, secondTry, answer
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

    // One at a time in the next two: the number at once then doesn't depend on how hot this Mac is.

    @Test("with one device tried at a time, no second try starts once its timeout doesn't fit", .timeLimit(.minutes(1)))
    func timeLimitWithOneAtATime() async {
        let fast = Self.fast(30), slow = (1...3).map { "10.0.1.\($0)" }
        // Tries may start for 3 s, and the first one takes longer than that.
        let network = FakeNetwork(fast: fast, others: Dictionary(uniqueKeysWithValues: slow.map { ($0, 300) })) { ip, timeout in
            if slow.contains(ip), timeout >= .milliseconds(500) {
                try? await Task.sleep(for: .milliseconds(3100))
            }
        }
        let accumulator = await Self.accumulator(listing: slow)

        await network.run(hosts: fast + slow, accumulator: accumulator, maxConcurrentHosts: 1, secondTriesBudget: .milliseconds(3500))

        await Self.expectOneSecondTry([.milliseconds(100), .milliseconds(500)], of: slow, network, accumulator)
    }

    @Test("when the shared timeout has grown to 1 s, a second try starts only if 1 s still fits", .timeLimit(.minutes(1)))
    func timeLimitWithALongTimeout() async {
        // The slow ones have had their 100 ms before the last ones are tried, whose answers use up
        // the whole timeout each time and so lift it to 1 s.
        let fast = Self.fast(30), slow = (1...3).map { "10.0.1.\($0)" }, last = (1...8).map { "10.0.2.\($0)" }
        let network = FakeNetwork(
            fast: fast, others: Dictionary(uniqueKeysWithValues: last.map { ($0, FakeNetwork.wholeTimeout) })
        ) { ip, timeout in
            // Tries may start for 3 s, and the first one takes longer than that.
            if slow.contains(ip), timeout >= .milliseconds(500) {
                try? await Task.sleep(for: .milliseconds(3100))
            }
        }
        let accumulator = await Self.accumulator(listing: slow + last)

        await network.run(hosts: fast + slow + last, accumulator: accumulator, maxConcurrentHosts: 1, secondTriesBudget: .seconds(4))

        await Self.expectOneSecondTry([.milliseconds(100), .seconds(1)], of: slow, network, accumulator)
    }

    @Test("an answer that comes after the time limit but before the cancel changes nothing", .timeLimit(.minutes(1)))
    func lateAnswerBeforeTheCancelChangesNothing() async {
        let fast = Self.fast(30)
        let secondTryConnects = Counter()
        // The answer takes as long as the second tries may, so it comes after their deadline. It
        // blocks the executor's only thread, which then runs all that follows from the answer
        // before the timer's wake-up, and so before the cancel.
        let network = FakeNetwork(fast: fast, others: [Self.slow: 300]) { ip, timeout in
            if ip == Self.slow, timeout >= .milliseconds(500), await secondTryConnects.increment() == 1 {
                Self.blockThread(seconds: 1.5)
            }
        }
        let accumulator = await Self.accumulator(listing: [Self.slow])

        await withTaskExecutorPreference(OwnWorkFirstExecutor()) {
            await network.run(hosts: fast + [Self.slow], accumulator: accumulator, secondTriesBudget: .milliseconds(1500))
        }

        #expect(network.tries(of: Self.slow) == [.milliseconds(100), .milliseconds(500)])
        let device = await accumulator.device(Self.slow)
        #expect(device?.latency == nil)
        #expect(device?.isCached == true)
    }

    @Test("an answer that comes in time but is saved after the time limit changes nothing", .timeLimit(.minutes(1)))
    func answerSavedTooLateChangesNothing() async throws {
        let fast = Self.fast(30)
        let budget = Duration.seconds(3)
        let accumulator = await Self.accumulator(listing: [Self.slow])
        let executor = OwnWorkFirstExecutor()
        let secondTryConnects = Counter()
        let times = Mutex<[Moment: ContinuousClock.Instant]>([:])
        // The answer comes at once, but another task has the accumulator's turn. It gives the turn
        // up once the time is over and the timer has gone off. The timer's wake-up, and so the
        // cancel, waits until the save has had its turn.
        let network = FakeNetwork(fast: fast, others: [Self.slow: 300]) { ip, timeout in
            if ip != Self.slow {
                times.withLock { $0[.lastReading] = .now }
            } else if timeout >= .milliseconds(500), await secondTryConnects.increment() == 1 {
                let start = ContinuousClock.now
                guard Self.occupy(accumulator, until: start + budget, andTimerWakes: executor) else { return }
                times.withLock { $0.merge([.secondTry: start, .answer: .now]) { $1 } }
            }
        }

        await withTaskExecutorPreference(executor) {
            await network.run(hosts: fast + [Self.slow], accumulator: accumulator, secondTriesBudget: budget)
        }

        // The order this test is about. The deadline is `budget` after a moment between the last
        // reading and the second try.
        let seen = times.withLock { $0 }
        let lastReading = try #require(seen[.lastReading])
        let secondTry = try #require(seen[.secondTry], "the other task had the turn before the answer came")
        let answer = try #require(seen[.answer])
        let handover = try #require(executor.handover)
        #expect(answer < lastReading + budget, "the answer came before the deadline")
        #expect(handover.time >= secondTry + budget, "the save got its turn after the deadline")
        #expect(handover.timerWaited, "the cancel was still to come")
        #expect(handover.saveWaited, "the save was waiting for its turn")

        #expect(network.tries(of: Self.slow) == [.milliseconds(100), .milliseconds(500)])
        let device = await accumulator.device(Self.slow)
        #expect(device?.latency == nil)
        #expect(device?.isCached == true)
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
        let (lastReading, reachLastReading) = AsyncStream.makeStream(of: ContinuousClock.Instant.self)
        let fast = Self.fast(3), slow = (1...3).map { "10.0.1.\($0)" }
        let network = FakeNetwork(fast: fast, others: Dictionary(uniqueKeysWithValues: slow.map { ($0, 300) })) { ip, _ in
            if fast.contains(ip), await readings.increment() == fast.count * 3 {
                await holder.lineUp()
                reachLastReading.yield(.now)
            }
        }
        let accumulator = await Self.accumulator(listing: slow)
        let ended = Counter()
        let scan = Task {
            await network.run(hosts: fast + slow, accumulator: accumulator, budget: slots, secondTriesBudget: .milliseconds(1500))
            let end = ContinuousClock.now
            reachLastReading.finish()
            _ = await ended.increment()
            return end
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
        let end = await scan.value
        var iterator = lastReading.makeAsyncIterator()
        let start = await iterator.next()

        #expect(endedInTime, "the phase kept waiting for a connection slot")
        // The 1.5 s, one timeout, and 2 s for a busy Mac.
        #expect(start.map { end - $0 } ?? .seconds(60) < .seconds(4))
        #expect(slotStillHeld != freedTooLate)
        for ip in slow {
            await Self.expectUntouched(ip, network, accumulator)
        }
    }

    // MARK: - Helpers

    /// One of the devices had a second try, whichever it is, and the others are untouched.
    private static func expectOneSecondTry(
        _ timeouts: [Duration], of ips: [String], _ network: FakeNetwork, _ accumulator: ScanAccumulator
    ) async {
        let triedAgain = ips.filter { network.tries(of: $0).count > 1 }
        #expect(triedAgain.count == 1)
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

    private static func blockThread(seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    /// Returns once another task has the accumulator's turn, or `false` if it doesn't get it. The
    /// task keeps the turn until `end`, and until a timer's wake-up waits at `executor`.
    private static func occupy(
        _ accumulator: ScanAccumulator, until end: ContinuousClock.Instant, andTimerWakes executor: OwnWorkFirstExecutor
    ) -> Bool {
        let isOccupied = DispatchSemaphore(value: 0)
        executor.holdOthers()
        Task.detached {
            await accumulator.upsertAnsweredDevices {
                isOccupied.signal()
                executor.waitForOthers(until: end)
                return []
            }
        }
        return isOccupied.wait(timeout: .now() + 10) == .success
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

/// One thread for a task and its children. What they queue from that thread runs before anything
/// queued from elsewhere, such as the wake-up of a timer.
private final class OwnWorkFirstExecutor: TaskExecutor {
    /// How the hold on the others ended.
    struct Handover {
        let time: ContinuousClock.Instant
        /// A job from elsewhere, the timer's wake-up, was being held.
        let timerWaited: Bool
        /// The next job came from elsewhere too: a save that had been waiting for its turn.
        var saveWaited = false
    }

    private struct Jobs {
        var own: [UnownedJob] = []
        var others: [UnownedJob] = []
        var holdsOthers = false
        /// The next job to arrive, from anywhere, goes first and ends the hold.
        var holdEndsWithNext = false
        var isRunning = false
        var handover: Handover?

        mutating func next() -> UnownedJob? {
            let next = !own.isEmpty ? own.removeFirst() : holdsOthers || others.isEmpty ? nil : others.removeFirst()
            isRunning = next != nil
            return next
        }
    }

    private let queue = DispatchQueue(label: "TCPProbeSecondTryTests.executor")
    private let isOnQueue = DispatchSpecificKey<Bool>()
    private let jobs = Mutex(Jobs())

    init() {
        queue.setSpecific(key: isOnQueue, value: true)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let isOwn = DispatchQueue.getSpecific(key: isOnQueue) == true
        jobs.withLock {
            if isOwn || $0.holdEndsWithNext {
                $0.own.append(job)
            } else {
                $0.others.append(job)
            }
            if $0.holdEndsWithNext {
                $0.holdsOthers = false
                $0.holdEndsWithNext = false
                $0.handover?.saveWaited = !isOwn
            }
        }
        queue.async {
            while let next = self.jobs.withLock({ $0.next() }) {
                next.runSynchronously(on: self.asUnownedTaskExecutor())
            }
        }
    }

    /// Jobs queued from elsewhere wait from now on.
    func holdOthers() {
        jobs.withLock { $0.holdsOthers = true }
    }

    var handover: Handover? { jobs.withLock { $0.handover } }

    /// Blocks until `end`, and until such a job waits and nothing else is left to run, for 10 s
    /// more at most. The hold then ends with the next job.
    func waitForOthers(until end: ContinuousClock.Instant) {
        while true {
            let now = ContinuousClock.now
            let isDone = jobs.withLock {
                let timerWaits = !$0.others.isEmpty
                let isReady = timerWaits && $0.own.isEmpty && !$0.isRunning
                guard now >= (isReady ? end : end + .seconds(10)) else { return false }
                $0.handover = Handover(time: now, timerWaited: timerWaits)
                $0.holdEndsWithNext = true
                return true
            }
            if isDone { return }
            usleep(1000)
        }
    }
}

/// Devices that answer on every port after a fixed time. No sockets, and no waiting.
private final class FakeNetwork: Sendable {
    /// For a device that always answers just before its timeout, however long that is.
    static let wholeTimeout = Double.infinity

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
        guard let latency = latencies[ip] else { return nil }
        if latency == Self.wholeTimeout { return timeout / .milliseconds(1) }
        return .milliseconds(latency) <= timeout ? latency : nil
    }
}
