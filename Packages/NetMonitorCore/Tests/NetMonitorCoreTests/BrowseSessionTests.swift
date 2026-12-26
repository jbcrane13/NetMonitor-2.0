import Foundation
import os
import Testing
@testable import NetMonitorCore

/// #887: one owner's sessions share a lifecycle queue, so a new browse waits for the old one's cancel.
@Suite("Browse session")
struct BrowseSessionTests {
    private final class FakeBrowser: BonjourBrowsing {
        let gate = DispatchSemaphore(value: 0)
        let state = OSAllocatedUnfairLock(initialState: (entered: false, cancelled: false, timedOut: false, followedCancel: false))
        private let held: Bool
        private let previous: FakeBrowser?

        init(held: Bool, after previous: FakeBrowser? = nil) {
            self.held = held
            self.previous = previous
        }

        var entered: Bool {
            state.withLock { $0.entered }
        }

        var cancelled: Bool {
            state.withLock { $0.cancelled }
        }

        /// Whether the previous browser was already cancelled when this one's start ran.
        var followedCancel: Bool {
            state.withLock { $0.followedCancel }
        }

        /// The watchdog ended a held start the test never released.
        var timedOut: Bool {
            state.withLock { $0.timedOut }
        }

        func start(queue _: DispatchQueue) {
            let followed = previous?.cancelled ?? false
            state.withLock { $0.followedCancel = followed
            $0.entered = true
            }
            // The test releases a held start. The watchdog only frees the thread, and says so.
            if held, gate.wait(timeout: .now() + 120) != .success {
                state.withLock { $0.timedOut = true }
            }
        }

        func cancel() {
            state.withLock { $0.cancelled = true }
        }
    }

    /// A restart while the old start is held: the old browser is cancelled before the new one starts.
    @Test func aNewStartWaitsForTheOldBrowsersCancel() async throws {
        let old = FakeBrowser(held: true)
        // Frees the start if the test leaves early.
        defer { old.gate.signal() }
        let new = FakeBrowser(held: false, after: old)
        let lifecycle = BrowseLifecycle()
        let first = BrowseSession(lifecycle: lifecycle)
        let second = BrowseSession(lifecycle: lifecycle)
        first.start(["_a._tcp"], results: .global(), make: { _ in old }, then: {})
        await waitUntil { old.entered }
        try #require(old.entered)

        first.stop()
        second.start(["_a._tcp"], results: .global(), make: { _ in new }, then: {})
        old.gate.signal()

        await waitUntil { new.entered && old.cancelled }
        try #require(!old.timedOut, "watchdog timeout: the held start ended without its release")
        #expect(new.followedCancel, "the new browser started before the old one was cancelled")
        #expect(old.cancelled)
        #expect(!new.cancelled)
        second.stop()
    }

    private func waitUntil(timeout: Duration = .seconds(30), _ condition: @Sendable () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
