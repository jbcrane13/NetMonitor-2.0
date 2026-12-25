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
                await backlog.wait()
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
        // Wall-clock watchdog for the intentionally broken version. Virtual time drives the cutoff.
        let finished = await AsyncDeadline.run(for: .seconds(5)) {
            await scan.value
            return true
        }
        #expect(finished == true, "the phase returned while the resolve remained held")
        #expect(await accumulator.snapshot().map(\.ipAddress) == ["198.51.100.7"])
        #expect(stops.withLock { $0 } == 1)

        await backlog.release()
        await scan.value
        let started = backlogStarts.withLock { $0 }
        #expect(await receivedSignals(started, from: replies.stream), "every released resolver returned")
        #expect(await accumulator.snapshot().map(\.ipAddress) == ["198.51.100.7"], "late answers cannot publish")
        #expect(started <= 8, "the cutoff stops refilling the eight-slot resolver")
        #expect(stops.withLock { $0 } == 1)
    }

    @Test("A held device-info query cannot hold or replace the resolved device")
    func deviceInfoCutoffKeepsResolvedDevice() async {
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
        #expect(await AsyncDeadline.run(for: .seconds(5)) {
            await scan.value
            return true
        } == true)
        let published = await accumulator.snapshot()
        #expect(published.map(\.ipAddress) == ["198.51.100.7"])
        #expect(published.first?.modelName == nil)

        await query.release()
        #expect(await receivedSignals(1, from: replied.stream))
        await scan.value
        let afterReply = await accumulator.snapshot()
        #expect(afterReply.map(\.ipAddress) == ["198.51.100.7"])
        #expect(afterReply.first?.modelName == nil, "a late model does not change the published scan")
        #expect(stops.withLock { $0 } == 1)
    }

    @Test("The work cutoff cancels an in-flight cached address lookup")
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

        clock.expireBudget()
        #expect(await receivedSignals(1, from: cancelled.stream, within: .seconds(5)))
        await lookup.release()
        await scan.value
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
        #expect(await receivedSignals(1, from: stopped.stream, within: .seconds(5)),
                "publication reaches browser cleanup while progress is still held")
        #expect(await accumulator.snapshot().map(\.ipAddress) == ["198.51.100.7"])

        await progress.release()
        await backlog.release()
        // The phase joins its progress delivery before returning.
        await scan.value
        #expect(progressCalls.withLock { $0 } == 1, "only the completed lookup reported resolution progress")
    }

    private func cancelAndJoin(_ scan: Task<Void, Never>, opening gates: [HeldBonjourReply]) async {
        scan.cancel()
        for gate in gates {
            await gate.release()
        }
        await scan.value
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
private final class BonjourTestClock: Sendable {
    private typealias Instant = ContinuousClock.Instant

    private struct State {
        var now: Instant
        var sleepers: [UUID: (Instant, CheckedContinuation<Void, Never>)] = [:]
    }

    private let start: Instant
    private let state: Mutex<State>

    init() {
        let start = ContinuousClock.now
        self.start = start
        state = Mutex(State(now: start))
    }

    var timing: BonjourScanPhase.Timing {
        .init(workBudget: .seconds(8), now: { self.state.withLock { $0.now } }, sleep: sleep)
    }

    func expireBudget() {
        advance(to: start + .seconds(8))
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

/// Models a callback that returns a real answer even after its waiting task was cancelled.
private actor HeldBonjourReply {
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
