import Foundation
import NetMonitorCore
import os

#if DEBUG
/// A ping stand-in for UI tests (#1026): every host answers at once in 73 ms, or never, and nothing
/// is sent. 127.x still goes to the real service: it stays on the device, and it is how a UI test
/// checks the Ping tool against real pings.
final class UITestFakePingService: PingServiceProtocol {
    private let real = PingService()
    private let answers: Bool

    /// Which calls of `ping`, counted from 1, go unanswered.
    private let silentPings: Set<Int>
    private let calls = OSAllocatedUnfairLock(initialState: 0)
    /// Every call after the first answers in 250 ms (#749).
    private let worsens: Bool
    /// Every call answers in 4.6 ms, to show how a fraction is rounded (#1217).
    private let fraction = ProcessInfo.processInfo.environment["UITEST_FAKE_PING"] == "fraction"
    /// The health score's third reading waits for Try Again, for up to a minute (#1200).
    private let waits = ProcessInfo.processInfo.environment["UITEST_FAKE_PING"] == "worsensSlowly"

    init(answers: Bool = true, silentPings: Set<Int> = [], worsens: Bool = false) {
        self.answers = answers
        self.silentPings = silentPings
        self.worsens = worsens
    }

    func ping(host: String, count: Int, timeout: TimeInterval) async -> AsyncStream<PingResult> {
        if host.hasPrefix("127."), ServiceUtilities.isIPv4Address(host) { return await real.ping(host: host, count: count, timeout: timeout) }
        let call = calls.withLock { count in
            count += 1
            return count
        }
        // The health score's probe is the only one that sends five.
        if waits, count == 5, call == 3 {
            for _ in 0 ..< 600 where UITestFakeMacInsight.explanations.withLock({ $0 }) < 2 {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        let answers = answers && !silentPings.contains(call)
        let time: Double = fraction ? 4.6 : worsens && call > 1 ? 250 : 73
        return AsyncStream { continuation in
            for index in 0..<count {
                continuation.yield(PingResult(
                    sequence: index + 1, host: host, ttl: answers ? 64 : nil, time: answers ? time : 0, isTimeout: !answers
                ))
            }
            continuation.finish()
        }
    }

    func stop() async {
        await real.stop()
    }

    func calculateStatistics(_ results: [PingResult], requestedCount: Int?) async -> PingStatistics? {
        await real.calculateStatistics(results, requestedCount: requestedCount)
    }
}
#endif

extension UITestBootstrap {
    /// The stand-in under `UITEST_FAKE_PING=1`, `worsens` (#749), `worsensSlowly` (#1200) or `fraction` (#1217). Nil otherwise, and always in release builds.
    static var pingService: (any PingServiceProtocol)? {
        #if DEBUG
        let mode = ProcessInfo.processInfo.environment["UITEST_FAKE_PING"]
        guard isUITesting, let mode, ["1", "worsens", "worsensSlowly", "fraction"].contains(mode) else { return nil }
        return UITestFakePingService(worsens: mode.hasPrefix("worsens"))
        #else
        return nil
        #endif
    }
}
