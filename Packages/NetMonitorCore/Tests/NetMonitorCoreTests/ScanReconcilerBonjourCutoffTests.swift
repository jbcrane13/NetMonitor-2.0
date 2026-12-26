import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore
@testable import NetworkScanKit

extension ScanReconcilerTests {
    @Test("Repeated Bonjour checkpoints keep the device that answers before the hard deadline")
    func bonjourCheckpointsKeepTheLateDevice() async throws {
        let (container, context) = try makeContext()
        _ = container
        let reconciler = try makeReconciler(context)
        // The same answers complete within the engine's 30 s budget if the phase waits past 25 s.
        let baseline = try await bonjourObservations(slowAnswer: true, cutOff: false)
        #expect(baseline.map(\.ipAddress) == ["198.51.100.7", "198.51.100.8"])
        try reconciler.reconcile(baseline + [scanned(0)], networkProfileID: home, scanDate: start, now: start)
        let known = try #require(rows(context).first { $0.ipAddress == "198.51.100.8" })
        let nonBonjour = try #require(rows(context).first { $0.ipAddress == scanned(0).ipAddress })

        for elapsed in [10.0, 20, 30] {
            let answers = try await bonjourObservations(slowAnswer: true, cutOff: true)
            #expect(answers.map(\.ipAddress) == ["198.51.100.7", "198.51.100.8"], "both answers were within the phase deadline")
            let time = minutes(elapsed)
            let outcome = try reconciler.reconcile(answers, networkProfileID: home, scanDate: time, now: time)
            #expect(known.status == .online, "the cutoff does not count as a miss at minute \(elapsed)")
            #expect(known.lastSeen == time, "the late reply refreshes presence")
            if case let .applied(_, _, events) = outcome {
                #expect(!events.contains { $0.memberIDs.contains(known.id) })
            }
        }
        #expect(nonBonjour.status == .offline, "a row confirmed by a different phase still consumes grace")

        // After the latest positive answer, one full scan without it is only one miss.
        let firstFullMiss = minutes(40)
        let otherAnswers = try await bonjourObservations(slowAnswer: false, cutOff: false)
        try reconciler.reconcile(otherAnswers, networkProfileID: home, scanDate: firstFullMiss, now: firstFullMiss)
        #expect(known.status == .online, "one miss does not consume the grace period")
    }

    @Test("Three full scans still mark a disappeared Bonjour-only device offline")
    func fullBonjourScansStillMarkAbsentDeviceOffline() async throws {
        let (container, context) = try makeContext()
        _ = container
        let reconciler = try makeReconciler(context)
        let baseline = try await bonjourObservations(slowAnswer: true, cutOff: false)
        try reconciler.reconcile(baseline, networkProfileID: home, scanDate: start, now: start)
        let known = try #require(rows(context).first { $0.ipAddress == "198.51.100.8" })

        for elapsed in [10.0, 20, 30] {
            let answers = try await bonjourObservations(slowAnswer: false, cutOff: false)
            let time = minutes(elapsed)
            try reconciler.reconcile(answers, networkProfileID: home, scanDate: time, now: time)
            #expect(known.status == (elapsed == 30 ? .offline : .online))
        }
        #expect(known.lastSeen == start)
    }

    private func bonjourObservations(slowAnswer: Bool, cutOff: Bool) async throws -> [DiscoveredDevice] {
        let clock = BonjourCoverageClock()
        let services = (slowAnswer ? ["Early", "Slow"] : ["Early"]).map {
            BonjourServiceInfo(name: $0, type: "_http._tcp.", domain: "local.")
        }
        let events = AsyncStream<Bool>.makeStream()
        let phase = BonjourScanPhase(
            serviceProvider: { services },
            stopProvider: nil,
            resolver: { service in
                if service.name == "Early" {
                    return BonjourResolution(hostTarget: "198.51.100.7", port: 80)
                }
                events.continuation.yield(false)
                try? await clock.sleep(until: clock.start + .seconds(27))
                return BonjourResolution(hostTarget: "198.51.100.8", port: 80)
            },
            addressResolver: { _ in [] },
            deviceInfoQuery: { _ in nil },
            timing: .init(workBudget: .seconds(cutOff ? 25 : 30), now: clock.now, sleep: clock.sleep)
        )
        let accumulator = ScanAccumulator()
        let scanContext = ScanContext(hosts: [], subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: .wifi)
        let scan = Task {
            await phase.execute(context: scanContext, accumulator: accumulator) { value in
                if value > 0.3, value < 1 { events.continuation.yield(true) }
            }
        }
        if slowAnswer {
            let ready = await AsyncDeadline.run(for: .seconds(5)) {
                var early = false
                var slow = false
                for await event in events.stream {
                    early = early || event
                    slow = slow || !event
                    if early && slow { return true }
                }
                return false
            }
            events.continuation.finish()
            guard ready == true else {
                await stop(scan, on: clock)
                try #require(ready == true, "the early result is buffered and the slow one is in flight")
                return []
            }
            if cutOff {
                clock.advance(to: clock.start + .seconds(25))
                let checkpoint = await AsyncDeadline.run(for: .seconds(5)) {
                    while !Task.isCancelled {
                        if await !accumulator.isEmpty { return true }
                        await Task.yield()
                    }
                    return false
                }
                #expect(checkpoint == true)
                #expect(await accumulator.sortedSnapshot().map(\.ipAddress) == ["198.51.100.7"])
            }
            clock.advance(to: clock.start + .seconds(27))
        }
        // Virtual time stands still from here, so a scan that waits for a later moment never ends.
        let finished = await ends(scan)
        if !finished { await stop(scan, on: clock) }
        try #require(finished, "the scan ended once its last answer was in")
        return await accumulator.sortedSnapshot()
    }

    private func ends(_ scan: Task<Void, Never>) async -> Bool {
        await AsyncDeadline.run(for: .seconds(5)) { await scan.value } != nil
    }

    /// Ends a scan that didn't end by itself: the clock passes every deadline it can wait for.
    private func stop(_ scan: Task<Void, Never>, on clock: BonjourCoverageClock) async {
        scan.cancel()
        clock.advance(to: clock.start + .seconds(60))
        if await !ends(scan) { Issue.record("the cancelled scan is still running") }
    }
}

private final class BonjourCoverageClock: Sendable {
    typealias Instant = ContinuousClock.Instant

    private struct State {
        var now: Instant
        var sleepers: [UUID: (Instant, CheckedContinuation<Void, Never>)] = [:]
    }

    let start: Instant
    private let state: Mutex<State>

    init() {
        let start = ContinuousClock.now
        self.start = start
        state = Mutex(State(now: start))
    }

    func now() -> Instant {
        state.withLock { $0.now }
    }

    func sleep(until instant: Instant) async throws {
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

    func advance(to instant: Instant) {
        let ready = state.withLock { state in
            state.now = max(state.now, instant)
            let ids = state.sleepers.compactMap { $0.value.0 <= state.now ? $0.key : nil }
            return ids.compactMap { state.sleepers.removeValue(forKey: $0)?.1 }
        }
        for sleeper in ready { sleeper.resume() }
    }
}
