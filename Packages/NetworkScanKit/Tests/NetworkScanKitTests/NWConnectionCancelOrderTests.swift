import Foundation
import Network
@testable import NetworkScanKit
import os
import Testing

/// The order the helper promises: `cancel()` is called on the connection before the caller
/// gets its result (#728). A stand-in takes the connection's place, and its cancel is slow,
/// so a caller resumed first would return while cancel was still running.
@Suite("withNWConnection cancels before it returns (#728)")
struct NWConnectionCancelOrderTests {
    private final class SlowCancel: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (started: 0, finished: 0))

        var started: Int { state.withLock(\.started) }
        var finished: Int { state.withLock(\.finished) }

        func cancel() {
            state.withLock { $0.started += 1 }
            Thread.sleep(forTimeInterval: 0.2)
            state.withLock { $0.finished += 1 }
        }
    }

    @Test("on .complete, cancel has run to its end by the time the helper returns")
    func completeCancelsBeforeReturning() async {
        let connection = SlowCancel()

        let result = await withConnectionOperation(
            start: { handler in handler(.ready) },
            cancel: { connection.cancel() },
            timeout: .seconds(5),
            timeoutValue: "timed-out"
        ) { state in
            if case .ready = state { return .complete("ready") }
            return nil
        }

        #expect(result == "ready")
        #expect(connection.finished == 1)
    }

    @Test("on timeout, cancel has run to its end by the time the helper returns")
    func timeoutCancelsBeforeReturning() async {
        let connection = SlowCancel()

        let result = await withConnectionOperation(
            start: { _ in },
            cancel: { connection.cancel() },
            timeout: .milliseconds(20),
            timeoutValue: "timed-out"
        ) { _ in nil }

        #expect(result == "timed-out")
        #expect(connection.finished == 1)
    }

    @Test("on .completeKeepAlive, cancel is not called")
    func keepAliveDoesNotCancel() async {
        let connection = SlowCancel()

        let result = await withConnectionOperation(
            start: { handler in handler(.ready) },
            cancel: { connection.cancel() },
            timeout: .seconds(5),
            timeoutValue: "timed-out"
        ) { state in
            if case .ready = state { return .completeKeepAlive("ready") }
            return nil
        }

        #expect(result == "ready")
        #expect(connection.started == 0)
    }
}
