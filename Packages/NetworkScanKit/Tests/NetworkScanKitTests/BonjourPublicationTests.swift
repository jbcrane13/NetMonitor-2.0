import Dispatch
import Foundation
import Synchronization
import Testing
@testable import NetworkScanKit

@Suite("Bonjour publication")
struct BonjourPublicationTests {
    private let context = ScanContext(hosts: [], subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: .wifi)
    private let earlyIP = "198.51.100.7"
    private let lateIP = "198.51.100.8"

    @Test("A service resolving past the cutoff cannot take the earlier hostname")
    func lateReplyBeforeCheckpointKeepsFirstHostname() async {
        let checkpoint = HeldBonjourReply()
        let late = HeldBonjourReply()
        let clock = BonjourTestClock(checkpointGate: checkpoint)
        let earlyBuffered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let phase = makeOfflinePhase(services: services(["First", "Second"]), resolver: { service in
            if service.name == "Second" { await late.wait() }
            return BonjourResolution(hostTarget: service.name.lowercased() + ".local.", port: 80)
        }, timing: clock.timing)
        let accumulator = ScanAccumulator()
        let scan = Task {
            await phase.execute(context: context, accumulator: accumulator) { value in
                if value > 0.3, value < 0.8 { earlyBuffered.continuation.yield(()) }
            }
        }
        let ready = await signals(1, from: earlyBuffered.stream)
        if ready {
            clock.expireBudget()
            clock.advance(by: .seconds(10))
            await late.release()
            #expect(await published(earlyIP, in: accumulator))
            #expect(await accumulator.snapshot().first?.hostname == "First")
        } else {
            scan.cancel()
            await late.release()
            Issue.record("the first answer did not reach the buffer")
        }
        await checkpoint.release()
        await scan.value
        if ready { #expect(await accumulator.snapshot().first?.hostname == "First") }
    }

    @Test("A phase cancelled before entry leaves the browser alone")
    func cancelledBeforeEntryDoesNotStopBrowser() async {
        let entry = HeldBonjourReply()
        let calls = Mutex(0)
        let phase = makeOfflinePhase(services: [], stopProvider: { calls.withLock { $0 += 1 } })
        let accumulator = ScanAccumulator()
        let scan = Task {
            await entry.wait()
            await phase.execute(context: context, accumulator: accumulator) { _ in }
        }
        scan.cancel()
        await entry.release()
        await scan.value
        #expect(calls.withLock { $0 } == 0)
    }

    @Test("A queued phase checkpoint reads replies buffered while the accumulator was busy")
    func phaseCheckpointReadsCurrentBufferAtAdmission() async {
        let clock = BonjourTestClock()
        let timing = clock.timing
        let executor = CheckpointTurnExecutor()
        let late = HeldBonjourReply()
        let earlyBuffered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let actorEntered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let lateBuffered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let releaseActor = DispatchSemaphore(value: 0)
        let releaseLatePublish = DispatchSemaphore(value: 0)
        let clockReadsAfterLateReply = Mutex<Int?>(nil)
        let gatedTiming = BonjourScanPhase.Timing(workBudget: timing.workBudget, now: {
            let lateWasBuffered = clockReadsAfterLateReply.withLock {
                guard let reads = $0 else { return false }
                $0 = reads + 1
                // The deadline worker checks the time when the reply arrives. The caller next
                // checks it after appending that reply and just before requesting publication.
                return reads == 1
            }
            if lateWasBuffered {
                lateBuffered.continuation.yield(())
                _ = releaseLatePublish.wait(timeout: .now() + .seconds(6))
            }
            return timing.now()
        }, sleep: { instant in
            try await timing.sleep(instant)
            if clock.isCheckpointDeadline(instant) { executor.markCheckpointWake() }
        })
        let phase = makeOfflinePhase(services: services(["Early", "Late"]), resolver: { service in
            if service.name == "Late" {
                await late.wait()
                clockReadsAfterLateReply.withLock { $0 = 0 }
                return BonjourResolution(hostTarget: lateIP, port: 80)
            }
            return BonjourResolution(hostTarget: earlyIP, port: 80)
        }, timing: gatedTiming)
        let accumulator = ScanAccumulator()
        let scan = Task(executorPreference: executor) {
            await phase.execute(context: context, accumulator: accumulator) { value in
                if value > 0.3, value < 0.8 { earlyBuffered.continuation.yield(()) }
            }
        }
        let earlyReady = await signals(1, from: earlyBuffered.stream)
        let blocker = Task {
            await holdTurn(on: accumulator, entered: actorEntered.continuation, until: releaseActor, timeout: .seconds(8))
        }
        let actorHeld = await signals(1, from: actorEntered.stream)
        clock.expireBudget()
        let checkpointQueued = await signals(1, from: executor.checkpointSubmitted.stream)
        clock.advance(by: .seconds(10))
        await late.release()
        let lateReady = await signals(1, from: lateBuffered.stream)
        releaseActor.signal()
        let heldUntilReleased = await blocker.value
        if earlyReady, actorHeld, checkpointQueued, lateReady, heldUntilReleased {
            #expect(await published(earlyIP, in: accumulator))
            #expect(await accumulator.sortedSnapshot().map(\.ipAddress) == [earlyIP, lateIP],
                    "the queued checkpoint must read the list after the late answer is buffered")
        } else {
            scan.cancel()
            Issue.record("could not stage the checkpoint before the late reply while the accumulator was busy")
        }
        releaseLatePublish.signal()
        await scan.value
    }

    @Test("Replaying the same list preserves its hostname, model, and claims")
    func publishIsIdempotent() async {
        let accumulator = ScanAccumulator()
        let first = observation("First", model: "Mac13,1")
        let second = observation("Second", model: "Mac16,10")
        await accumulator.upsertAnsweredDevices { [first, second] }
        await accumulator.upsertAnsweredDevices { [first, second] }

        let device = await accumulator.snapshot().first
        #expect(device?.hostname == "First")
        #expect(device?.modelName == "Mac16,10")
        #expect(device?.bonjourClaims == first.bonjourClaims + second.bonjourClaims)
    }

    @Test("A publish awaiting its actor turn writes nothing if cancelled before admission")
    func cancelledBeforePublishTurnWritesNothing() async {
        let accumulator = ScanAccumulator()
        let occupied = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let submitted = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let release = DispatchSemaphore(value: 0)
        let blocker = Task { await holdTurn(on: accumulator, entered: occupied.continuation, until: release) }
        let ready = await signals(1, from: occupied.stream)
        #expect(ready)
        let device = observation("First", model: "Mac13,1")
        let reads = Mutex(0)
        let waiting = Task {
            submitted.continuation.yield(())
            await accumulator.upsertAnsweredDevices {
                reads.withLock { $0 += 1 }
                return [device]
            }
        }
        #expect(await signals(1, from: submitted.stream))
        waiting.cancel()
        release.signal()
        #expect(await blocker.value)
        await waiting.value
        #expect(reads.withLock { $0 } == 0)
        #expect(await accumulator.isEmpty)
    }

    @Test("Cancellation between two saved same-IP reports cannot restore the older model")
    func midBatchReplayKeepsAlreadySavedNewerModel() async {
        let accumulator = ScanAccumulator()
        let first = observation("First", model: "Mac13,1")
        let second = observation("Second", model: "Mac16,10")
        await accumulator.upsertAnsweredDevices { [first, second] }
        let seeded = await accumulator.snapshot().first
        #expect(seeded?.modelName == "Mac16,10")
        #expect(seeded?.bonjourClaims == first.bonjourClaims + second.bonjourClaims)
        let modelAtCancellation = Mutex<String?>(nil)

        let replay = Task {
            await accumulator.upsertAnsweredDevices {
                // Inject the first write in the admitted actor turn. This places cancellation
                // exactly between the old model being restored and the second report's upsert.
                accumulator.assumeIsolated { isolatedAccumulator in
                    isolatedAccumulator.upsert(first)
                    let observed = isolatedAccumulator.snapshot().first?.modelName
                    modelAtCancellation.withLock { $0 = observed }
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return [second]
            }
        }
        await replay.value
        #expect(modelAtCancellation.withLock { $0 } == "Mac13,1")
        #expect(await accumulator.snapshot().first?.modelName == "Mac16,10")
    }

    @Test("Cancellation during the snapshot read lets the admitted batch finish")
    func cancelledAfterAdmissionFinishesBatch() async {
        let accumulator = ScanAccumulator()
        let first = observation("First", model: "Mac13,1")
        let second = observation("Second", model: "Mac16,10")
        let publish = Task {
            await accumulator.upsertAnsweredDevices {
                withUnsafeCurrentTask { $0?.cancel() }
                return [first, second]
            }
            return Task.isCancelled
        }
        #expect(await publish.value)
        let device = await accumulator.snapshot().first
        #expect(device?.hostname == "First")
        #expect(device?.modelName == "Mac16,10")
        #expect(device?.bonjourClaims == first.bonjourClaims + second.bonjourClaims)
    }

    @Test("A late TXT model publishes with another model query still held")
    func lateTXTModelPublishesBeforeScanCanFinish() async {
        let clock = BonjourTestClock()
        let late = HeldBonjourReply()
        let held = HeldBonjourReply()
        let started = AsyncStream<Void>.makeStream()
        let phase = makeOfflinePhase(services: services(["Model", "Held"]), resolver: { service in
            BonjourResolution(hostTarget: service.name == "Model" ? earlyIP : lateIP, port: 80)
        }, deviceInfoQuery: { name in
            started.continuation.yield(())
            if name == "Model" {
                await late.wait()
                return "Mac16,10"
            }
            await held.wait()
            return nil
        }, timing: clock.timing)
        let accumulator = ScanAccumulator()
        let scan = Task { await phase.execute(context: context, accumulator: accumulator) { _ in } }
        let ready = await signals(2, from: started.stream)
        if ready {
            clock.expireBudget()
            #expect(await published(earlyIP, in: accumulator))
            #expect(await accumulator.sortedSnapshot().first?.modelName == nil)
            clock.advance(by: .seconds(10))
            await late.release()
            let updated = await AsyncDeadline.run(for: .seconds(2)) {
                while !Task.isCancelled {
                    if await accumulator.sortedSnapshot().first?.modelName == "Mac16,10" { return true }
                    await Task.yield()
                }
                return false
            }
            #expect(updated == true, "the late model must publish while the second query is held")
        } else {
            Issue.record("both model queries did not start")
        }
        scan.cancel()
        await late.release()
        await held.release()
        await scan.value
        if ready { #expect(await accumulator.sortedSnapshot().first?.modelName == "Mac16,10") }
    }

    @Test("An in-budget late reply survives interruption with another resolver still held", arguments: [false, true])
    func lateReplySurvivesInterruption(engineTimesOut: Bool) async {
        let clock = BonjourTestClock()
        let late = HeldBonjourReply()
        let held = HeldBonjourReply()
        let started = AsyncStream<Void>.makeStream()
        let cancelled = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let returned = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let heldIP = "198.51.100.9"
        let phase = makeOfflinePhase(services: services(["Early", "Late", "Held"]), resolver: { service in
            switch service.name {
            case "Early":
                return BonjourResolution(hostTarget: earlyIP, port: 80)
            case "Late":
                started.continuation.yield(())
                await late.wait()
                return BonjourResolution(hostTarget: lateIP, port: 80)
            default:
                defer { returned.continuation.yield(()) }
                await withTaskCancellationHandler {
                    started.continuation.yield(())
                    await held.wait()
                } onCancel: {
                    cancelled.continuation.yield(())
                }
                return BonjourResolution(hostTarget: heldIP, port: 80)
            }
        }, timing: clock.timing)
        let engine = ScanEngine(phaseTimeout: .seconds(4))
        let accumulator = engine.accumulator
        let pipeline = ScanPipeline(steps: [.init(phases: [phase], concurrent: false)])
        let earlyBuffered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let onProgress: @Sendable (Double) async -> Void = { progress in
            if progress > 0.3, progress < 0.6 { earlyBuffered.continuation.yield(()) }
        }
        let scan = Task {
            if engineTimesOut {
                return await engine.scan(pipeline: pipeline, context: context) { progress, _ in await onProgress(progress) }
            }
            await phase.execute(context: context, accumulator: accumulator, onProgress: onProgress)
            return await accumulator.sortedSnapshot()
        }
        guard await signals(2, from: started.stream), await signals(1, from: earlyBuffered.stream) else {
            scan.cancel()
            await late.release()
            await held.release()
            _ = await scan.value
            Issue.record("the early answer and both pending resolvers never became ready")
            return
        }

        clock.expireBudget()
        #expect(await published(earlyIP, in: accumulator))
        clock.advance(by: .seconds(10))
        await late.release()
        #expect(await published(lateIP, in: accumulator), "the late reply is visible before the scan ends")

        // The virtual phase clock stays below its hard deadline. Only the real engine timer
        // (or explicit cancellation in the other case) can end the scan while Held waits.
        if !engineTimesOut { scan.cancel() }
        let observedCancellation = await signals(1, from: cancelled.stream, within: .seconds(6))
        #expect(observedCancellation, "the engine timeout or explicit cancel reached the held resolver")
        if !observedCancellation { scan.cancel() }
        let snapshot = await AsyncDeadline.run(for: .seconds(3)) { await scan.value }
        #expect(snapshot?.map(\.ipAddress) == [earlyIP, lateIP])
        if snapshot == nil { scan.cancel() }
        await held.release()
        #expect(await signals(1, from: returned.stream))
        _ = await scan.value
        #expect(await accumulator.sortedSnapshot().map(\.ipAddress) == [earlyIP, lateIP])
    }

    private func holdTurn(
        on _: isolated ScanAccumulator,
        entered: AsyncStream<Void>.Continuation,
        until release: DispatchSemaphore,
        timeout: DispatchTimeInterval = .seconds(3)
    ) -> Bool {
        entered.yield(())
        return release.wait(timeout: .now() + timeout) == .success
    }

    private func services(_ names: [String]) -> [BonjourServiceInfo] {
        names.map { BonjourServiceInfo(name: $0, type: "_http._tcp.", domain: "local.") }
    }

    private func observation(_ name: String, model: String) -> DiscoveredDevice {
        DiscoveredDevice(
            ipAddress: earlyIP, hostname: name, vendor: nil, macAddress: nil, latency: nil,
            discoveredAt: Date(), source: .bonjour, identity: DeviceIdentity(model: IdentityValue(model, source: .bonjour)),
            bonjourClaims: [HostClaim(host: name.lowercased() + ".local", service: name, address: earlyIP)]
        )
    }

    private func published(_ ip: String, in accumulator: ScanAccumulator) async -> Bool {
        await AsyncDeadline.run(for: .seconds(2)) {
            while !Task.isCancelled {
                if await accumulator.contains(ip: ip) { return true }
                await Task.yield()
            }
            return false
        } == true
    }

    private func signals(
        _ count: Int, from stream: AsyncStream<Void>, within timeout: Duration = .seconds(3)
    ) async -> Bool {
        await AsyncDeadline.run(for: timeout) {
            var iterator = stream.makeAsyncIterator()
            for _ in 0..<count {
                guard await iterator.next() != nil else { return false }
            }
            return true
        } == true
    }
}

extension BonjourPublicationTests {
    @Test("A published buffer lets an empty reply refill the resolver while the accumulator is busy")
    func emptyReplyRefillsWithAccumulatorBusy() async {
        let clock = BonjourTestClock()
        let empty = HeldBonjourReply()
        let held = HeldBonjourReply()
        let started = AsyncStream<Void>.makeStream()
        let buffered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let refilled = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let names = ["Early", "Empty"] + (1...7).map { "Held \($0)" } + ["Refill"]
        let phase = makeOfflinePhase(services: services(names), resolver: { service in
            switch service.name {
            case "Early":
                return BonjourResolution(hostTarget: earlyIP, port: 80)
            case "Empty":
                started.continuation.yield(())
                await empty.wait()
                return nil
            case "Refill":
                refilled.continuation.yield(())
                await held.wait()
                return nil
            default:
                started.continuation.yield(())
                await held.wait()
                return nil
            }
        }, timing: clock.timing)
        let accumulator = ScanAccumulator()
        let scan = Task {
            await phase.execute(context: context, accumulator: accumulator) { value in
                if value > 0.3, value < 0.4 { buffered.continuation.yield(()) }
            }
        }
        #expect(await signals(8, from: started.stream))
        #expect(await signals(1, from: buffered.stream))
        clock.expireBudget()
        #expect(await published(earlyIP, in: accumulator))

        let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let releaseActor = DispatchSemaphore(value: 0)
        let blocker = Task {
            await holdTurn(on: accumulator, entered: entered.continuation, until: releaseActor, timeout: .seconds(8))
        }
        let actorHeld = await signals(1, from: entered.stream)
        if actorHeld {
            await empty.release()
            #expect(await signals(1, from: refilled.stream, within: .seconds(2)),
                    "the empty reply must refill before the accumulator is released")
        } else {
            Issue.record("the accumulator turn was not held")
        }
        scan.cancel()
        releaseActor.signal()
        #expect(await blocker.value)
        await empty.release()
        await held.release()
        await scan.value
    }

    @Test("The last address before cutoff survives interruption with and without a delayed checkpoint", arguments: [false, true])
    func preCutoffReplySurvivesInterruption(checkpointDelayed: Bool) async {
        let checkpoint = HeldBonjourReply()
        let clock = BonjourTestClock(checkpointGate: checkpointDelayed ? checkpoint : nil)
        let early = HeldBonjourReply()
        let empty = HeldBonjourReply()
        let held = HeldBonjourReply()
        let started = AsyncStream<Void>.makeStream()
        let buffered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let phase = makeOfflinePhase(services: services(["Before cutoff", "Empty", "Held"]), resolver: { service in
            started.continuation.yield(())
            switch service.name {
            case "Before cutoff":
                await early.wait()
                return BonjourResolution(hostTarget: earlyIP, port: 80)
            case "Empty":
                await empty.wait()
                return nil
            default:
                await held.wait()
                return nil
            }
        }, timing: clock.timing)
        let accumulator = ScanAccumulator()
        let scan = Task {
            await phase.execute(context: context, accumulator: accumulator) { value in
                if value > 0.3, value < 0.6 { buffered.continuation.yield(()) }
            }
        }
        #expect(await signals(3, from: started.stream))
        clock.advance(by: .milliseconds(7750))
        await early.release()
        #expect(await signals(1, from: buffered.stream))
        #expect(await accumulator.isEmpty)
        clock.expireBudget()
        if checkpointDelayed { await empty.release() }
        #expect(await published(earlyIP, in: accumulator),
                "the checkpoint or the empty reply must publish the unadmitted device")

        scan.cancel()
        await checkpoint.release()
        await empty.release()
        await held.release()
        await scan.value
        #expect(await accumulator.snapshot().map(\.ipAddress) == [earlyIP])
    }

    @Test("A late nonempty reply publishes between two empty completions")
    func nonemptyReplyPublishesBetweenEmptyReplies() async {
        let clock = BonjourTestClock()
        let before = HeldBonjourReply()
        let late = HeldBonjourReply()
        let after = HeldBonjourReply()
        let held = HeldBonjourReply()
        let started = AsyncStream<Void>.makeStream()
        let firstEmpty = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let secondEmpty = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let phase = makeOfflinePhase(services: services(["Empty before", "Late", "Empty after", "Held"]), resolver: { service in
            started.continuation.yield(())
            switch service.name {
            case "Empty before": await before.wait()
            case "Late":
                await late.wait()
                return BonjourResolution(hostTarget: lateIP, port: 80)
            case "Empty after": await after.wait()
            default: await held.wait()
            }
            return nil
        }, timing: clock.timing)
        let accumulator = ScanAccumulator()
        let scan = Task {
            await phase.execute(context: context, accumulator: accumulator) { value in
                if (0.4..<0.5).contains(value) { firstEmpty.continuation.yield(()) }
                if (0.7..<0.8).contains(value) { secondEmpty.continuation.yield(()) }
            }
        }
        #expect(await signals(4, from: started.stream))
        clock.expireBudget()
        await before.release()
        #expect(await signals(1, from: firstEmpty.stream))
        await late.release()
        #expect(await published(lateIP, in: accumulator))
        await after.release()
        #expect(await signals(1, from: secondEmpty.stream))

        scan.cancel()
        await held.release()
        await scan.value
        #expect(await accumulator.snapshot().map(\.ipAddress) == [lateIP])
    }
}

// Observe the checkpoint's actual suspension at the occupied accumulator. Checking
// only that its clock woke would leave a race with the snapshot read before the call.
private final class CheckpointTurnExecutor: TaskExecutor, Sendable {
    let checkpointSubmitted = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let queue = DispatchQueue(label: "Bonjour checkpoint test", attributes: .concurrent)
    private let marker = UUID().uuidString

    func markCheckpointWake() {
        Thread.current.threadDictionary[marker] = true
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let pending = UnownedJob(job)
        queue.async { [self] in
            let thread = Thread.current
            pending.runSynchronously(on: asUnownedTaskExecutor())
            if thread.threadDictionary[marker] as? Bool == true {
                thread.threadDictionary.removeObject(forKey: marker)
                checkpointSubmitted.continuation.yield(())
            }
        }
    }
}
