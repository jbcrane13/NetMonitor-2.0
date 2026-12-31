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

    init(answers: Bool = true, silentPings: Set<Int> = []) {
        self.answers = answers
        self.silentPings = silentPings
    }

    func ping(host: String, count: Int, timeout: TimeInterval) async -> AsyncStream<PingResult> {
        if host.hasPrefix("127."), ServiceUtilities.isIPv4Address(host) { return await real.ping(host: host, count: count, timeout: timeout) }
        let call = calls.withLock { count in
            count += 1
            return count
        }
        let answers = answers && !silentPings.contains(call)
        return AsyncStream { continuation in
            for index in 0..<count {
                continuation.yield(PingResult(
                    sequence: index + 1, host: host, ttl: answers ? 64 : nil, time: answers ? 73 : 0, isTimeout: !answers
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
    /// The stand-in under `UITEST_FAKE_PING=1`. Nil otherwise, and always in release builds.
    static var pingService: (any PingServiceProtocol)? {
        #if DEBUG
        guard isUITesting, ProcessInfo.processInfo.environment["UITEST_FAKE_PING"] == "1" else { return nil }
        return UITestFakePingService()
        #else
        return nil
        #endif
    }
}
