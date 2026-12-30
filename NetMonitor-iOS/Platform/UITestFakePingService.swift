import Foundation
import NetMonitorCore

#if DEBUG
/// A ping stand-in for UI tests (#1026): every host answers at once in 73 ms, or never, and nothing
/// is sent. 127.x still goes to the real service: it stays on the device, and it is how a UI test
/// checks the Ping tool against real pings.
final class UITestFakePingService: PingServiceProtocol {
    private let real = PingService()
    private let answers: Bool

    init(answers: Bool = true) {
        self.answers = answers
    }

    func ping(host: String, count: Int, timeout: TimeInterval) async -> AsyncStream<PingResult> {
        if host.hasPrefix("127."), ServiceUtilities.isIPv4Address(host) { return await real.ping(host: host, count: count, timeout: timeout) }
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
