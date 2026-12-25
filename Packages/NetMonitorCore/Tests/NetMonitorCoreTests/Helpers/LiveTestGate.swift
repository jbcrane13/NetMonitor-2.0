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

    /// Gates the tests that use the real ip-api.com service. Off unless
    /// `NETMONITOR_PROVIDER_TESTS=1` is set; `NETMONITOR_LIVE_TESTS=1` alone doesn't run them.
    /// Every other test that contacts a provider uses `.liveProvider`. Never put both on one test.
    static var allowsProviderCalls: Bool {
        ProcessInfo.processInfo.environment["NETMONITOR_PROVIDER_TESTS"] == "1"
    }
}

extension Trait where Self == ConditionTrait {
    /// Skips a test or suite that can contact an external internet provider (Cloudflare,
    /// WHOIS/RDAP servers, public TLS sites and the like; for ip-api.com see
    /// ``LiveTestGate/allowsProviderCalls``) unless
    /// `NETMONITOR_LIVE_TESTS=1` is set. `.tags(.integration)` alone does not skip anything. This
    /// keeps the known external calls out of the default `swift test` run and the CI coverage gate.
    /// The skip reason appears in the test output, so skipped live tests are visible.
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
