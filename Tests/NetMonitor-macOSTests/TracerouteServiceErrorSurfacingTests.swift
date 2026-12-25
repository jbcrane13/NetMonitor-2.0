import Testing
import Foundation
import os
@testable import NetMonitorCore

/// Tests that TracerouteService surfaces errors rather than silently swallowing them.
///
/// TracerouteService.performHTTPTracerouteFallback() uses `try?` on URLSession calls
/// (lines ~277, 297) — network failures silently return `false`, causing the stream
/// to complete with zero meaningful hops. These tests verify observable outcomes when
/// various failure modes occur.
///
/// Note: these use the public `trace()` API and verify the stream output for known-bad inputs
/// that exercise error paths. Only the localhost trace replaces parts of the service.
struct TracerouteServiceErrorSurfacingTests {

    // MARK: - DNS Resolution Failure

    @Test("Unresolvable host yields a timeout hop instead of empty stream", .liveNetwork)
    func unresolvableHostYieldsTimeoutHop() async {
        let service = TracerouteService()
        let stream = await service.trace(host: "this.host.definitely.does.not.exist.invalid", maxHops: 5, timeout: 1.0)

        var hops: [TracerouteHop] = []
        for await hop in stream {
            hops.append(hop)
        }

        // The service should yield at least one hop indicating the failure,
        // not silently produce an empty stream.
        #expect(!hops.isEmpty, "DNS failure should yield at least one timeout hop, not an empty stream")
        #expect(hops[0].isTimeout == true, "First hop should be marked as timeout for unresolvable host")
        #expect(hops[0].ipAddress == nil, "Unresolvable host should have nil IP address")
    }

    @Test("Empty hostname yields a timeout hop")
    func emptyHostnameYieldsTimeoutHop() async {
        let service = TracerouteService()
        let stream = await service.trace(host: "", maxHops: 5, timeout: 1.0)

        var hops: [TracerouteHop] = []
        for await hop in stream {
            hops.append(hop)
        }

        // Empty hostname should not silently complete — it should surface the problem.
        #expect(!hops.isEmpty, "Empty hostname should produce at least one hop indicating failure")
        #expect(hops[0].isTimeout == true)
    }

    // MARK: - Stop/Cancellation Behavior

    @Test("Stopping trace before completion sets isRunning to false", .liveNetwork)
    func stoppingTraceSetsIsRunningFalse() async {
        let service = TracerouteService()
        // Start a trace to an unresolvable host (will finish quickly)
        let stream = await service.trace(host: "unresolvable.invalid.host.test", maxHops: 3, timeout: 0.5)

        // Consume the stream
        for await _ in stream {}

        let running = await service.isRunning
        #expect(running == false, "running should be false after trace completes")
    }

    @Test("Calling stop() before trace completes does not leave service in inconsistent state", .liveNetwork)
    func stopDuringTraceDoesNotLeaveInconsistentState() async {
        let service = TracerouteService()
        let stream = await service.trace(host: "unresolvable.invalid.host.test", maxHops: 3, timeout: 0.5)

        // Stop immediately
        await service.stop()

        // Drain remaining items
        for await _ in stream {}

        let running = await service.isRunning
        #expect(running == false, "Service should not be stuck in running state after stop()")
    }

    // MARK: - Max Hops Boundary

    @Test("maxHops of 1 with unresolvable host still yields a hop", .liveNetwork)
    func maxHopsOneWithBadHostStillYieldsHop() async {
        let service = TracerouteService()
        let stream = await service.trace(host: "nonexistent.invalid", maxHops: 1, timeout: 0.5)

        var hops: [TracerouteHop] = []
        for await hop in stream {
            hops.append(hop)
        }

        #expect(!hops.isEmpty, "Even with maxHops=1, an unresolvable host should yield a timeout hop")
    }

    /// The stand-ins leave one thing to keep this trace from check-host.net: the rule that a
    /// remote node can't reach loopback. The ping answers and the link check says "elsewhere",
    /// because a loopback target counts as on-link and the trace would end before that rule.
    /// The TCP step is real, to 127.0.0.1.
    @Test("Trace to localhost completes, and check-host.net is asked nothing", .timeLimit(.minutes(1)))
    func traceToLocalhostCompletesWithoutHanging() async {
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let session = MockURLProtocol.makeSession { _ in
            requests.withLock { $0 += 1 }
            throw URLError(.badServerResponse)
        }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: session),
            probe: { target, _, _ in ICMPResponse(kind: .echoReply(sequence: 1), sourceIP: target, rtt: 1) },
            linkStanding: { _ in .elsewhere }
        )

        var hops: [TracerouteHop] = []
        for await hop in await service.trace(host: "127.0.0.1", maxHops: 3, timeout: 1.0) {
            hops.append(hop)
        }

        #expect(requests.withLock { $0 } == 0)
        #expect(!hops.isEmpty)
        let running = await service.isRunning
        #expect(running == false, "Trace to localhost should complete and set running to false")
    }
}
