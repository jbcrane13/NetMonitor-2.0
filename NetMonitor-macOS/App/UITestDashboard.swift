import Foundation
import NetMonitorCore

/// Stand-ins for what the dashboard asks the network by itself (#1153), for Debug builds launched with `--uitesting`:
/// - `UITEST_FAKE_ISP=1`: the public IP address is ``publicIP``, and no service is asked for it;
/// - `UITEST_FAKE_PING=1`: every host answers in 73 ms, and nothing is sent. 127.x still gets a real ping.
///
/// The names are the iPhone's. Everything else, and every release build, gets nil.
enum UITestDashboard {
    static let publicIP = "192.0.2.42"

    static func publicIPService(_ launch: Launch = Launch()) -> (any PublicIPLookupServiceProtocol)? {
        #if DEBUG
        launch.has("UITEST_FAKE_ISP") ? FixedPublicIP() : nil
        #else
        nil
        #endif
    }

    static func pingService(
        _ launch: Launch = Launch(),
        real: @autoclosure () -> any PingServiceProtocol = PingService()
    ) -> (any PingServiceProtocol)? {
        #if DEBUG
        launch.has("UITEST_FAKE_PING") ? FixedPing(real: real()) : nil
        #else
        nil
        #endif
    }

    /// ``pingService(_:)`` as the Connectivity card pings.
    static func anchorPing(_ launch: Launch = Launch()) -> ConnectivityCardViewModel.AnchorPing? {
        guard let service = pingService(launch) else { return nil }
        return { host in await service.ping(host: host, count: 1, timeout: 3).first { !$0.isTimeout }?.time }
    }

    /// How the app was launched; tests pass their own.
    struct Launch {
        var arguments = ProcessInfo.processInfo.arguments
        var environment = ProcessInfo.processInfo.environment

        func has(_ name: String) -> Bool {
            arguments.contains("--uitesting") && environment[name] == "1"
        }
    }
}

#if DEBUG
private struct FixedPublicIP: PublicIPLookupServiceProtocol {
    func lookup() async throws -> String { UITestDashboard.publicIP }
}

private final class FixedPing: PingServiceProtocol {
    private let real: any PingServiceProtocol

    init(real: any PingServiceProtocol) {
        self.real = real
    }

    func ping(host: String, count: Int, timeout: TimeInterval) async -> AsyncStream<PingResult> {
        if host.hasPrefix("127."), ServiceUtilities.isIPv4Address(host) { return await real.ping(host: host, count: count, timeout: timeout) }
        let results = (0 ..< count).map { PingResult(sequence: $0 + 1, host: host, ttl: 64, time: 73) }
        return AsyncStream { continuation in
            results.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }

    func stop() async { await real.stop() }

    func calculateStatistics(_ results: [PingResult], requestedCount: Int?) async -> PingStatistics? {
        await real.calculateStatistics(results, requestedCount: requestedCount)
    }
}
#endif
