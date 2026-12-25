import NetworkScanKit
import Testing
@testable import NetMonitorCore

@MainActor
struct CompanionSendGateTests {
    @MainActor
    private final class Transport {
        private var inFlight: [@MainActor @Sendable (Bool) -> Void] = []
        private(set) var sent = 0

        func enqueue(_ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
            sent += 1
            inFlight.append(completion)
        }

        func completeNext(success: Bool = true) {
            if !inFlight.isEmpty {
                inFlight.removeFirst()(success)
            }
        }

        func finish() {
            for completion in inFlight {
                completion(false)
            }
            inFlight.removeAll()
        }

        func waitForSendCount(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while sent < count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(sent >= count)
        }
    }

    @Test func cancellationReleasesTheWaiterButKeepsTheScanSlotUntilTransportFinishes() async throws {
        let gate = CompanionSendGate()
        let wire = Transport()
        defer { wire.finish() }

        let first = Task { await gate.send(.command(.init(action: .scanDevices)), enqueue: wire.enqueue) }
        try await wire.waitForSendCount(1)
        first.cancel()
        #expect(await AsyncDeadline.run(for: .milliseconds(300)) { await first.value } == false)

        let retry = Task { await gate.send(.command(.init(action: .refreshDevices)), enqueue: wire.enqueue) }
        #expect(await AsyncDeadline.run(for: .milliseconds(300)) { await retry.value } == false)
        #expect(wire.sent == 1)

        wire.completeNext()
        let next = Task { await gate.send(.command(.init(action: .scanDevices)), enqueue: wire.enqueue) }
        try await wire.waitForSendCount(2)
        wire.completeNext()
        #expect(await AsyncDeadline.run(for: .milliseconds(300)) { await next.value } == true)
    }

    @Test func disconnectResolvesAllWaitersAndAnOldCompletionCannotReleaseTheNewScanSlot() async throws {
        let gate = CompanionSendGate()
        let oldWire = Transport()
        let newWire = Transport()
        defer {
            oldWire.finish()
            newWire.finish()
        }

        let oldScan = Task { await gate.send(.command(.init(action: .scanDevices)), enqueue: oldWire.enqueue) }
        try await oldWire.waitForSendCount(1)
        let oldOther = Task { await gate.send(.command(.init(action: .ping)), enqueue: oldWire.enqueue) }
        try await oldWire.waitForSendCount(2)
        gate.linkEnded()
        #expect(await AsyncDeadline.run(for: .milliseconds(300)) { await oldScan.value } == false)
        #expect(await AsyncDeadline.run(for: .milliseconds(300)) { await oldOther.value } == false)

        let newScan = Task { await gate.send(.command(.init(action: .scanDevices)), enqueue: newWire.enqueue) }
        try await newWire.waitForSendCount(1)
        oldWire.completeNext()
        oldWire.completeNext()
        let retry = Task { await gate.send(.command(.init(action: .refreshDevices)), enqueue: newWire.enqueue) }
        #expect(await AsyncDeadline.run(for: .milliseconds(300)) { await retry.value } == false)
        #expect(newWire.sent == 1)
        newWire.completeNext(success: false)
        #expect(await AsyncDeadline.run(for: .milliseconds(300)) { await newScan.value } == false)
    }
}
