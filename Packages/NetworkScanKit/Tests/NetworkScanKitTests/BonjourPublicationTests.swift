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

    @Test("A delayed checkpoint cannot put the older model back")
    func delayedCheckpointKeepsLatestModel() async {
        let accumulator = ScanAccumulator()
        let first = observation("First", model: "Mac13,1")
        let second = observation("Second", model: "Mac16,10")
        let buffer = Mutex([first])
        let snapshot: @Sendable () -> [DiscoveredDevice] = { buffer.withLock { $0 } }
        let checkpoint = HeldBonjourReply()
        let staged = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let checkpointTask = Task {
            staged.continuation.yield(())
            await checkpoint.wait()
            await accumulator.upsertAnsweredDevices(snapshot)
        }
        let ready = await signals(1, from: staged.stream)
        #expect(ready)
        buffer.withLock { $0.append(second) }
        await accumulator.upsertAnsweredDevices(snapshot)
        await checkpoint.release()
        await checkpointTask.value

        let device = await accumulator.snapshot().first
        #expect(device?.hostname == "First")
        #expect(device?.modelName == "Mac16,10")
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
        let snapshot = await AsyncDeadline.run(for: .seconds(6)) { await scan.value }
        #expect(snapshot?.map(\.ipAddress) == [earlyIP, lateIP])
        if snapshot == nil { scan.cancel() }
        #expect(await signals(1, from: cancelled.stream))
        await held.release()
        #expect(await signals(1, from: returned.stream))
        _ = await scan.value
        #expect(await accumulator.sortedSnapshot().map(\.ipAddress) == [earlyIP, lateIP])
    }

    private func holdTurn(
        on _: isolated ScanAccumulator,
        entered: AsyncStream<Void>.Continuation,
        until release: DispatchSemaphore
    ) -> Bool {
        entered.yield(())
        return release.wait(timeout: .now() + .seconds(3)) == .success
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

    private func signals(_ count: Int, from stream: AsyncStream<Void>) async -> Bool {
        await AsyncDeadline.run(for: .seconds(3)) {
            var iterator = stream.makeAsyncIterator()
            for _ in 0..<count {
                guard await iterator.next() != nil else { return false }
            }
            return true
        } == true
    }
}
