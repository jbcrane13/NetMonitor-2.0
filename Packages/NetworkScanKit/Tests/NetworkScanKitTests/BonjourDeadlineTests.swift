import Foundation
import Synchronization
import Testing
@testable import NetworkScanKit

@Suite("Bonjour work cutoff")
struct BonjourDeadlineTests {
    private let context = ScanContext(hosts: [], subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: .wifi)

    @Test("The cutoff keeps a resolved device while the resolver backlog is still held")
    func resolverBacklogKeepsEarlyDevice() async {
        let clock = BonjourTestClock()
        let backlog = HeldBonjourReply()
        let replies = AsyncStream<Void>.makeStream()
        let events = AsyncStream<Bool>.makeStream()
        let stops = Mutex(0)
        let backlogStarts = Mutex(0)
        let backlogCancels = Mutex(0)
        let services = [service("Early")] + (1...12).map { service("Backlog-\($0)") }
        let phase = makeOfflinePhase(
            services: services,
            stopProvider: { stops.withLock { $0 += 1 } },
            resolver: { service in
                if service.name == "Early" {
                    return BonjourResolution(hostTarget: "early.local.", port: 80)
                }
                backlogStarts.withLock { $0 += 1 }
                events.continuation.yield(false)
                defer { replies.continuation.yield(()) }
                await withTaskCancellationHandler {
                    await backlog.wait()
                } onCancel: {
                    backlogCancels.withLock { $0 += 1 }
                }
                return BonjourResolution(hostTarget: "late.local.", port: 80)
            },
            addressResolver: { $0 == "early.local." ? ["198.51.100.7"] : ["198.51.100.8"] },
            timing: clock.timing
        )
        let accumulator = ScanAccumulator()
        let scan = Task {
            await phase.execute(context: context, accumulator: accumulator) { progress in
                if progress > 0.3, progress < 0.9 {
                    events.continuation.yield(true)
                }
            }
        }
        let ready = await AsyncDeadline.run(for: .seconds(10)) {
            var bufferedDevice = false
            var heldResolve = false
            for await wasBuffered in events.stream {
                bufferedDevice = bufferedDevice || wasBuffered
                heldResolve = heldResolve || !wasBuffered
                if bufferedDevice && heldResolve { return true }
            }
            return false
        }
        events.continuation.finish()
        guard ready == true else {
            await cancelAndJoin(scan, opening: [backlog])
            Issue.record("the fast device did not reach the buffer with a resolve still pending")
            return
        }

        clock.expireBudget()
        #expect(await checkpointPublished(in: accumulator))
        #expect(backlogCancels.withLock { $0 } == 0, "in-flight lookups continue after the checkpoint")
        #expect(stops.withLock { $0 } == 0)
        clock.expireGrace()
        // Wall-clock watchdog for the intentionally broken version. Virtual time drives the cutoff.
        let finished = await AsyncDeadline.run(for: .seconds(5)) {
            await scan.value
            return true
        }
        #expect(finished == true, "the phase returned while the resolve remained held")
        #expect(await accumulator.snapshot().map(\.ipAddress) == ["198.51.100.7"])
        #expect(stops.withLock { $0 } == 1)

        await backlog.release()
        await finishes(scan)
        let started = backlogStarts.withLock { $0 }
        #expect(await receivedSignals(started, from: replies.stream), "every released resolver returned")
        #expect(await accumulator.snapshot().map(\.ipAddress) == ["198.51.100.7"], "late answers cannot publish")
        #expect(started <= 8, "the hard deadline stops refilling the eight-slot resolver")
        #expect(backlogCancels.withLock { $0 } == started)
        #expect(stops.withLock { $0 } == 1)
    }

    @Test("The checkpoint keeps a device and only an in-budget TXT reply enriches it", arguments: [true, false])
    func deviceInfoCutoffKeepsResolvedDevice(replyBeforeDeadline: Bool) async {
        let clock = BonjourTestClock()
        let query = HeldBonjourReply()
        let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let replied = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let stops = Mutex(0)
        let services = [service("Early")]
        let phase = makeOfflinePhase(
            services: services,
            stopProvider: { stops.withLock { $0 += 1 } },
            deviceInfoQuery: { _ in
                started.continuation.yield(())
                await query.wait()
                replied.continuation.yield(())
                return "Mac16,10"
            },
            timing: clock.timing
        )
        let accumulator = ScanAccumulator()
        let scan = Task { await phase.execute(context: context, accumulator: accumulator) { _ in } }
        guard await receivedSignals(1, from: started.stream) else {
            await cancelAndJoin(scan, opening: [query])
            Issue.record("the device-info query never started")
            return
        }
        #expect(await accumulator.isEmpty, "a buffered device is not visible while the phase runs")

        clock.expireBudget()
        #expect(await checkpointPublished(in: accumulator))
        let published = await accumulator.snapshot()
        #expect(published.map(\.ipAddress) == ["198.51.100.7"])
        #expect(published.first?.modelName == nil)

        if replyBeforeDeadline {
            clock.advance(by: .seconds(10))
            await query.release()
        } else {
            clock.expireGrace()
        }
        let finished = await AsyncDeadline.run(for: .seconds(5)) {
            await scan.value
            return true
        }
        #expect(finished == true)
        if finished != true { scan.cancel() }
        await query.release()
        #expect(await receivedSignals(1, from: replied.stream))
        await finishes(scan)
        let afterReply = await accumulator.snapshot()
        #expect(afterReply.map(\.ipAddress) == ["198.51.100.7"])
        #expect(afterReply.first?.modelName == (replyBeforeDeadline ? "Mac16,10" : nil))
        #expect(stops.withLock { $0 } == 1)
    }

    @Test("The hard deadline cancels an in-flight cached address lookup")
    func cutoffCancelsAddressLookup() async {
        let clock = BonjourTestClock()
        let lookup = HeldBonjourReply()
        let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let cancelled = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let services = [service("Held")]
        let phase = makeOfflinePhase(
            services: services,
            addressResolver: { _ in
                await withTaskCancellationHandler {
                    started.continuation.yield(())
                    await lookup.wait()
                    return ["198.51.100.8"]
                } onCancel: {
                    cancelled.continuation.yield(())
                }
            },
            timing: clock.timing
        )
        let accumulator = ScanAccumulator()
        let scan = Task { await phase.execute(context: context, accumulator: accumulator) { _ in } }
        guard await receivedSignals(1, from: started.stream) else {
            await cancelAndJoin(scan, opening: [lookup])
            Issue.record("the cached address lookup never started")
            return
        }

        clock.expireGrace()
        #expect(await receivedSignals(1, from: cancelled.stream, within: .seconds(5)))
        await lookup.release()
        await finishes(scan)
        #expect(await accumulator.isEmpty)
    }

    @Test("A held progress callback cannot delay publication at the cutoff")
    func heldProgressDoesNotDelayPublication() async {
        let clock = BonjourTestClock()
        let backlog = HeldBonjourReply()
        let progress = HeldBonjourReply()
        let heldResolvers = AsyncStream<Void>.makeStream()
        let heldProgress = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let stopped = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let progressCalls = Mutex(0)
        let services = [service("Early")] + (1...4).map { service("Pending-\($0)") }
        let phase = makeOfflinePhase(
            services: services,
            stopProvider: { stopped.continuation.yield(()) },
            resolver: { service in
                if service.name == "Early" {
                    return BonjourResolution(hostTarget: "198.51.100.7", port: 80)
                }
                heldResolvers.continuation.yield(())
                await backlog.wait()
                return BonjourResolution(hostTarget: "198.51.100.8", port: 80)
            },
            timing: clock.timing
        )
        let accumulator = ScanAccumulator()
        let scan = Task {
            await phase.execute(context: context, accumulator: accumulator) { value in
                guard value > 0.3, value < 1.0 else { return }
                let isFirst = progressCalls.withLock {
                    $0 += 1
                    return $0 == 1
                }
                if isFirst {
                    heldProgress.continuation.yield(())
                    await progress.wait()
                }
            }
        }
        guard await receivedSignals(4, from: heldResolvers.stream),
              await receivedSignals(1, from: heldProgress.stream)
        else {
            await cancelAndJoin(scan, opening: [progress, backlog])
            Issue.record("the four lookups and the progress callback did not all suspend")
            return
        }

        clock.expireBudget()
        #expect(await checkpointPublished(in: accumulator))
        clock.expireGrace()
        #expect(await receivedSignals(1, from: stopped.stream, within: .seconds(5)),
                "publication reaches browser cleanup while progress is still held")
        #expect(await accumulator.snapshot().map(\.ipAddress) == ["198.51.100.7"])

        await progress.release()
        await backlog.release()
        // The phase joins its progress delivery before returning.
        await finishes(scan)
        #expect(progressCalls.withLock { $0 } == 1, "only the completed lookup reported resolution progress")
    }

    @Test("In-flight and queued addresses can publish after the checkpoint unless cancelled", arguments: [false, true])
    func addressesAfterCheckpoint(cancel: Bool) async {
        let clock = BonjourTestClock()
        let held = HeldBonjourReply()
        let calls = BonjourCallLog()
        let started = AsyncStream<Void>.makeStream()
        let replied = AsyncStream<Void>.makeStream()
        let stops = Mutex(0)
        let progress = Mutex<[Double]>([])
        let services = [service("Early")] + (1...8).map { service("Held-\($0)") } + [service("Queued")]
        let phase = makeOfflinePhase(
            services: services,
            stopProvider: { stops.withLock { $0 += 1 } },
            calls: calls,
            resolver: { service in
                if service.name == "Early" {
                    return BonjourResolution(hostTarget: "198.51.100.7", port: 80)
                }
                if service.name == "Queued" {
                    return BonjourResolution(hostTarget: "198.51.100.9", port: 80)
                }
                defer { replied.continuation.yield(()) }
                started.continuation.yield(())
                await held.wait()
                return BonjourResolution(hostTarget: "198.51.100.8", port: 80)
            },
            timing: clock.timing
        )
        let accumulator = ScanAccumulator()
        let scan = Task {
            await phase.execute(context: context, accumulator: accumulator) { value in
                progress.withLock { $0.append(value) }
            }
        }
        guard await receivedSignals(8, from: started.stream) else {
            await cancelAndJoin(scan, opening: [held])
            Issue.record("the eight resolver slots never filled")
            return
        }

        clock.expireBudget()
        #expect(await checkpointPublished(in: accumulator))
        #expect(await accumulator.sortedSnapshot().map(\.ipAddress) == ["198.51.100.7"])
        #expect(await !calls.resolves.contains("Queued|_http._tcp."))
        #expect(stops.withLock { $0 } == 0, "the checkpoint is not the end of the phase")

        if cancel { scan.cancel() }
        clock.advance(by: .seconds(10))
        await held.release()
        #expect(await receivedSignals(8, from: replied.stream))
        let finished = await AsyncDeadline.run(for: .seconds(5)) {
            await scan.value
            return true
        }
        #expect(finished == true)
        if finished != true { await cancelAndJoin(scan, opening: [held]) }
        let expected = cancel ? ["198.51.100.7"] : ["198.51.100.7", "198.51.100.8", "198.51.100.9"]
        #expect(await accumulator.sortedSnapshot().map(\.ipAddress) == expected)
        #expect(stops.withLock { $0 } == 1)
        let reported = progress.withLock { $0 }
        #expect(reported == reported.sorted())
    }

    @Test("A cancelled task cannot publish a batch to the scan accumulator")
    func cancelledAccumulatorWriterCannotPublish() async {
        let accumulator = ScanAccumulator()
        let gate = HeldBonjourReply()
        let device = DiscoveredDevice(
            ipAddress: "198.51.100.7", hostname: nil, vendor: nil, macAddress: nil, latency: nil,
            discoveredAt: Date(), source: .bonjour
        )
        let writer = Task {
            await gate.wait()
            await accumulator.upsertAnsweredDevices { [device] }
        }
        writer.cancel()
        await gate.release()
        await writer.value
        #expect(await accumulator.isEmpty)
    }

    private func checkpointPublished(in accumulator: ScanAccumulator) async -> Bool {
        await AsyncDeadline.run(for: .seconds(5)) {
            while !Task.isCancelled {
                if await !accumulator.isEmpty { return true }
                await Task.yield()
            }
            return false
        } == true
    }

    private func cancelAndJoin(_ scan: Task<Void, Never>, opening gates: [HeldBonjourReply]) async {
        scan.cancel()
        for gate in gates {
            await gate.release()
        }
        await finishes(scan)
    }

    private func receivedSignals(
        _ count: Int, from stream: AsyncStream<Void>, within timeout: Duration = .seconds(10)
    ) async -> Bool {
        await AsyncDeadline.run(for: timeout) {
            var signals = stream.makeAsyncIterator()
            for _ in 0..<count {
                guard await signals.next() != nil else { return false }
            }
            return true
        } == true
    }

    private func service(_ name: String) -> BonjourServiceInfo {
        BonjourServiceInfo(name: name, type: "_http._tcp.", domain: "local.")
    }
}

/// Browse polls advance virtual time. Work timers wait for the test to advance the same clock.
final class BonjourTestClock: Sendable {
    private typealias Instant = ContinuousClock.Instant

    private struct State {
        var now: Instant
        var sleepers: [UUID: (Instant, CheckedContinuation<Void, Never>)] = [:]
    }

    private let start: Instant
    private let state: Mutex<State>
    private let checkpointGate: HeldBonjourReply?

    init(checkpointGate: HeldBonjourReply? = nil) {
        let start = ContinuousClock.now
        self.start = start
        self.checkpointGate = checkpointGate
        state = Mutex(State(now: start))
    }

    var timing: BonjourScanPhase.Timing {
        .init(workBudget: .seconds(8), now: { self.state.withLock { $0.now } }, sleep: sleep)
    }

    func isCheckpointDeadline(_ instant: ContinuousClock.Instant) -> Bool {
        instant == start + .seconds(8)
    }

    func expireBudget() {
        advance(by: .seconds(8))
    }

    func expireGrace() {
        advance(by: .seconds(13))
    }

    func advance(by duration: Duration) {
        advance(to: start + duration)
    }

    private func sleep(until instant: Instant) async throws {
        if instant <= start + .seconds(6) {
            advance(to: instant)
            return
        }

        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let registered = state.withLock { state in
                    guard !Task.isCancelled, state.now < instant else { return false }
                    state.sleepers[id] = (instant, continuation)
                    return true
                }
                if !registered { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.1.resume()
        }
        try Task.checkCancellation()
        if isCheckpointDeadline(instant), let checkpointGate {
            await checkpointGate.wait()
            try Task.checkCancellation()
        }
    }

    private func advance(to instant: Instant) {
        let ready = state.withLock { state in
            state.now = max(state.now, instant)
            let ids = state.sleepers.compactMap { $0.value.0 <= state.now ? $0.key : nil }
            return ids.compactMap { state.sleepers.removeValue(forKey: $0)?.1 }
        }
        for sleeper in ready {
            sleeper.resume()
        }
    }
}

/// Waits for a task that should be ending. A held reply ignores cancellation, so the wait has a
/// limit of its own, and the test fails instead of hanging.
@discardableResult
func finishes<Value: Sendable>(
    _ task: Task<Value, Never>, _ name: String = "the scan", sourceLocation: SourceLocation = #_sourceLocation
) async -> Value? {
    let value = await AsyncDeadline.run(for: .seconds(5)) { await task.value }
    if value == nil {
        task.cancel()
        Issue.record("\(name) did not finish", sourceLocation: sourceLocation)
    }
    return value
}

/// Models a callback that returns a real answer even after its waiting task was cancelled.
actor HeldBonjourReply {
    private var isReleased = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isReleased else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        isReleased = true
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
    }
}
