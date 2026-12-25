import Synchronization
import Testing
@testable import NetMonitorCore
@testable import NetworkScanKit

@Suite("Quiet Bonjour tier scheduling")
@MainActor
struct BonjourTier2ScheduleTests {
    @Test("A quiet scan finds a workstation advertised only by the later tier")
    func quietBrowseFindsTier2OnlyWorkstation() async throws {
        let fixture = ScheduledBonjourFixture(advertisesWorkstation: true)
        let accumulator = try await runQuietPhase(fixture)
        let stop = try #require(fixture.browseDuration)
        #expect(await accumulator.snapshot().map(\.ipAddress) == [fixture.workstationIP], "The quiet browse stopped at +\(stop).")
    }

    @Test("An empty quiet scan still finishes at two seconds")
    func emptyQuietBrowseKeepsExistingDuration() async throws {
        let fixture = ScheduledBonjourFixture(advertisesWorkstation: false)
        let accumulator = try await runQuietPhase(fixture)
        #expect(await accumulator.isEmpty)
        #expect(fixture.browseDuration == .seconds(2))
    }

    @Test("Stopping before half a second prevents the later browser batch")
    func stopBeforeHalfSecondPreventsLaterBrowsers() async throws {
        let fixture = ScheduledBonjourFixture(advertisesWorkstation: true, holdFirstPoll: true)
        let later = startLaterTypes(in: fixture)
        defer { later.cancel() }
        try #require(await fixture.armed())
        let phase = fixture.phase(stopping: later)
        let scan = Task { await phase.execute(context: fixture.context, accumulator: ScanAccumulator()) { _ in } }
        defer { scan.cancel() }
        try #require(await fixture.firstPollIsWaiting())
        fixture.advanceToQuarterSecond()
        scan.cancel()
        await scan.value
        await later.value
        #expect(fixture.browseDuration == .milliseconds(250))
        #expect(!fixture.startedLaterTypes)
    }

    private func runQuietPhase(_ fixture: ScheduledBonjourFixture) async throws -> ScanAccumulator {
        let later = startLaterTypes(in: fixture)
        defer { later.cancel() }
        try #require(await fixture.armed())
        let accumulator = ScanAccumulator()
        await fixture.phase(stopping: later).execute(context: fixture.context, accumulator: accumulator) { _ in }
        await later.value
        return accumulator
    }

    private func startLaterTypes(in fixture: ScheduledBonjourFixture) -> Task<Void, Never> {
        BonjourDiscoveryService.scheduleLaterTypes(sleep: fixture.parkLaterTypes) {
            fixture.didStartLaterTypes()
        }
    }
}

private final class ScheduledBonjourFixture: Sendable {
    private struct Times {
        var now: ContinuousClock.Instant
        var scheduled: ContinuousClock.Instant?
        var started: ContinuousClock.Instant?
        var stopped: ContinuousClock.Instant?
    }

    let workstationIP = "198.51.100.27"
    private let start = ContinuousClock.now
    private let times: Mutex<Times>
    private let advertisesWorkstation: Bool
    private let holdFirstPoll: Bool
    private let armedSignal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let allowStart = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let didStart = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let wroteFirstPoll = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let interrupted = AsyncStream<Void>.makeStream()

    init(advertisesWorkstation: Bool, holdFirstPoll: Bool = false) {
        self.advertisesWorkstation = advertisesWorkstation
        self.holdFirstPoll = holdFirstPoll
        times = Mutex(Times(now: start))
    }

    var context: ScanContext { ScanContext(hosts: [], subnetFilter: { [workstationIP] in $0 == workstationIP }, localIP: nil) }
    var browseDuration: Duration? { times.withLock { $0.stopped.map { $0 - start } } }
    var startedLaterTypes: Bool { times.withLock { $0.started != nil } }

    func advanceToQuarterSecond() { times.withLock { $0.now = start + .milliseconds(250) } }

    func armed() async -> Bool { await observed(armedSignal.stream) }
    func firstPollIsWaiting() async -> Bool { await observed(wroteFirstPoll.stream) }

    func parkLaterTypes(for duration: Duration) async throws {
        times.withLock { $0.scheduled = start + duration }
        armedSignal.continuation.yield(())
        var gate = allowStart.stream.makeAsyncIterator()
        _ = await gate.next()
        try Task.checkCancellation()
    }

    func didStartLaterTypes() {
        times.withLock { $0.started = $0.now }
        didStart.continuation.yield(())
    }

    func phase(stopping later: Task<Void, Never>) -> BonjourScanPhase {
        BonjourScanPhase(
            serviceProvider: {
                let isVisible = self.times.withLock { times in
                    self.advertisesWorkstation && times.stopped == nil &&
                        (times.started.map { times.now - $0 >= .milliseconds(250) } ?? false)
                }
                return isVisible ? [BonjourServiceInfo(name: "Tier2 Workstation", type: "_workstation._tcp.", domain: "local.")] : []
            },
            stopProvider: {
                self.times.withLock { $0.stopped = $0.now }
                later.cancel()
            },
            resolver: { _ in BonjourResolution(hostTarget: self.workstationIP, port: 9) },
            addressResolver: { _ in [] },
            deviceInfoQuery: { _ in nil },
            timing: .init(now: { self.times.withLock { $0.now } }, sleep: sleepUntilPoll)
        )
    }

    private func sleepUntilPoll(_ deadline: ContinuousClock.Instant) async throws {
        if holdFirstPoll, deadline == start + .milliseconds(500) {
            wroteFirstPoll.continuation.yield(())
            var gate = interrupted.stream.makeAsyncIterator()
            _ = await gate.next()
            try Task.checkCancellation()
        }
        if deadline > start + .seconds(6) {
            // These cases do not advance to the checkpoint or resolver deadline.
            let timer = AsyncStream<Void>.makeStream()
            defer { timer.continuation.finish() }
            var gate = timer.stream.makeAsyncIterator()
            _ = await gate.next()
            try Task.checkCancellation()
            return
        }

        let scheduled = times.withLock { clock -> ContinuousClock.Instant? in
            guard let due = clock.scheduled, clock.started == nil, due <= deadline else { return nil }
            clock.now = due
            return due
        }
        if scheduled != nil {
            // Let the actual scheduled start run before the poll takes its snapshot,
            // even when the main actor is under load.
            allowStart.continuation.yield(())
            if await !observed(didStart.stream) { Issue.record("the later browser batch did not start after its clock opened") }
        }
        times.withLock { $0.now = deadline }
        try Task.checkCancellation()
    }

    private func observed(_ stream: AsyncStream<Void>) async -> Bool {
        await AsyncDeadline.run(for: .seconds(3)) {
            var event = stream.makeAsyncIterator()
            return await event.next() != nil
        } == true
    }
}
