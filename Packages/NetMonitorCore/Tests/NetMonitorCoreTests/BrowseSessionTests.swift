import Foundation
import os
import Testing
@testable import NetMonitorCore

/// #887: `BrowseSession` is public, so it can't count on its caller's queue being serial.
@Suite("Browse session")
struct BrowseSessionTests {
    private final class FakeBrowser: BonjourBrowsing {
        let gate = DispatchSemaphore(value: 0)
        let state = OSAllocatedUnfairLock(initialState: (entered: false, cancelled: false))
        private let held: Bool

        init(held: Bool) {
            self.held = held
        }

        var entered: Bool {
            state.withLock { $0.entered }
        }

        var cancelled: Bool {
            state.withLock { $0.cancelled }
        }

        func start(queue _: DispatchQueue) {
            state.withLock { $0.entered = true }
            if held {
                _ = gate.wait(timeout: .now() + 5)
            }
        }

        func cancel() {
            state.withLock { $0.cancelled = true }
        }
    }

    /// The first browser is up and the second's start is held. The first one's cancel is the sign
    /// that the queued cancel block ran: on a queue that isn't serial it runs at once, misses the
    /// second browser, and that one is never cancelled.
    @Test func aStopDuringASlowStartStillCancelsOnAConcurrentQueue() async throws {
        let up = FakeBrowser(held: false)
        let slow = FakeBrowser(held: true)
        let session = BrowseSession(control: DispatchQueue(label: "test.concurrent", attributes: .concurrent))
        session.start(["_a._tcp", "_b._tcp"], results: .global(), make: { $0 == "_a._tcp" ? up : slow }, then: {})
        await waitUntil { slow.entered }
        try #require(slow.entered)

        session.stop()
        await waitUntil(timeout: .seconds(1)) { up.cancelled }
        #expect(!up.cancelled, "the cancel block overtook the held start")
        slow.gate.signal()

        await waitUntil { up.cancelled && slow.cancelled }
        #expect(up.cancelled)
        #expect(slow.cancelled)
    }

    private func waitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
