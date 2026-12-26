import Foundation
import os
import Testing
@testable import NetMonitorCore

/// #887: `BrowseSession` is public, so it can't count on its caller's queue being serial.
@Suite("Browse session")
struct BrowseSessionTests {
    private final class HeldBrowser: BonjourBrowsing {
        let gate = DispatchSemaphore(value: 0)
        let state = OSAllocatedUnfairLock(initialState: (entered: false, cancelled: false))

        func start(queue _: DispatchQueue) {
            state.withLock { $0.entered = true }
            _ = gate.wait(timeout: .now() + 2)
        }

        func cancel() {
            state.withLock { $0.cancelled = true }
        }
    }

    @Test func aStopDuringASlowStartStillCancelsOnAConcurrentQueue() async throws {
        let browser = HeldBrowser()
        let session = BrowseSession(control: DispatchQueue(label: "test.concurrent", attributes: .concurrent))
        session.start(["_netmon._tcp"], results: .global(), make: { _ in browser }, then: {})
        await waitUntil { browser.state.withLock { $0.entered } }
        try #require(browser.state.withLock { $0.entered })

        session.stop()
        // Time for an unordered cancel to run while the start is still held.
        try await Task.sleep(for: .milliseconds(200))
        browser.gate.signal()

        await waitUntil { browser.state.withLock { $0.cancelled } }
        #expect(browser.state.withLock { $0.cancelled })
    }

    private func waitUntil(_ condition: @Sendable () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
