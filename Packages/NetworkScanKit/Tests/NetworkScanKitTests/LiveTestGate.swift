import Foundation
import Testing

/// Opt-in switch for tests that need the real network.
///
/// Set `NETMONITOR_LIVE_TESTS=1` in the test process environment to run them (the same switch
/// NetMonitorCore and the app test targets use). The default `swift test` run, which the CI
/// coverage gate executes, leaves them out. A few default tests still ask the system resolver about
/// loopback or text that isn't an address, and some send LAN or RFC 5737 probes (ARP, TCP probe,
/// Bonjour). None of these is known to reach a provider.
enum LiveTestGate {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["NETMONITOR_LIVE_TESTS"] == "1"
    }
}

extension Trait where Self == ConditionTrait {
    /// Skips a test that asks the system DNS resolver for a name or PTR record that can leave the
    /// host (the query goes to whatever resolver the machine is configured with), unless
    /// `NETMONITOR_LIVE_TESTS=1` is set. `.tags(.integration)` alone does not skip anything.
    /// The skip reason appears in the test output, so skipped live tests are visible.
    static var liveNetwork: Self {
        .enabled(
            if: LiveTestGate.isEnabled,
            "Uses the system DNS resolver or the real network; set NETMONITOR_LIVE_TESTS=1 to run"
        )
    }
}
