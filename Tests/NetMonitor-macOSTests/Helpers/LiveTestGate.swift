import Foundation
import Testing

/// Gates test suites that need a real LAN, live Bonjour peers, or other
/// environment-dependent resources that cannot be made deterministic in place.
///
/// Set `NETMONITOR_LIVE_TESTS=1` in the test process environment to enable them
/// (via xcodebuild, `TEST_RUNNER_NETMONITOR_LIVE_TESTS=1` — only `TEST_RUNNER_`-prefixed
/// variables are forwarded into the test process).
///
/// Not to be confused with `NETMONITOR_LIVE_SCAN`, which gates
/// `DeviceDiscoveryCoordinatorLiveScanTests` specifically (running the live discovery
/// scan) — the two flags have different meanings and neither substitutes for the other.
enum LiveTestGate {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["NETMONITOR_LIVE_TESTS"] == "1"
    }
}

extension Trait where Self == ConditionTrait {
    /// Skips a test that can contact an external internet provider (public ping anchors,
    /// Cloudflare speed test, check-host.net and the like) unless `NETMONITOR_LIVE_TESTS=1`
    /// is set (via xcodebuild: `TEST_RUNNER_NETMONITOR_LIVE_TESTS=1`). This keeps the known
    /// external calls out of the default unit-test run and the CI coverage gate; the skip reason
    /// shows in the test output.
    static var liveProvider: Self {
        .enabled(
            if: LiveTestGate.isEnabled,
            "Contacts an external provider; set NETMONITOR_LIVE_TESTS=1 to run"
        )
    }
}

extension Trait where Self == ConditionTrait {
    /// Skips a test that asks the system DNS resolver for a name or PTR record that can leave the
    /// host (the query goes to whatever resolver the machine is configured with), unless
    /// `NETMONITOR_LIVE_TESTS=1` is set. Use `.liveProvider` when the test also contacts the
    /// provider behind the name.
    static var liveNetwork: Self {
        .enabled(
            if: LiveTestGate.isEnabled,
            "Uses the system DNS resolver or the real network; set NETMONITOR_LIVE_TESTS=1 to run"
        )
    }
}
