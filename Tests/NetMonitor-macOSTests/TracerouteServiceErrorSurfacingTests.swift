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

    @Test("A host that can't be looked up is an unknown route, not an empty stream", .liveNetwork)
    func unresolvableHostIsUnknown() async {
        let service = TracerouteService()
        let stream = await service.trace(host: "this.host.definitely.does.not.exist.invalid", maxHops: 5, timeout: 1.0)

        var report = TraceReport(host: "")
        for await event in stream { report.add(event) }

        #expect(report.texts == ["This device couldn't trace the route."])
        #expect(report.offer == nil)
    }

    @Test("An empty hostname is an unknown route")
    func emptyHostnameIsUnknown() async {
        let service = TracerouteService()
        let stream = await service.trace(host: "", maxHops: 5, timeout: 1.0)

        var report = TraceReport(host: "")
        for await event in stream { report.add(event) }

        #expect(report.texts == ["This device couldn't trace the route."])
        #expect(report.offer == nil)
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

    @Test("maxHops of 1 with unresolvable host still says so", .liveNetwork)
    func maxHopsOneWithBadHostStillYieldsHop() async {
        let service = TracerouteService()
        let stream = await service.trace(host: "nonexistent.invalid", maxHops: 1, timeout: 0.5)

        var report = TraceReport(host: "")
        for await event in stream { report.add(event) }

        #expect(!report.texts.isEmpty)
    }

    /// The stand-ins leave one thing to keep this trace from check-host.net: the rule that a
    /// remote node can't reach loopback. The ping answers and the link check says "elsewhere",
    /// because a loopback target counts as on-link and the trace would end before that rule.
    @Test("Trace to localhost completes, and check-host.net is asked nothing, not even after a tap", .timeLimit(.minutes(1)))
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

        var report = TraceReport(host: "127.0.0.1")
        for await event in await service.trace(host: "127.0.0.1", maxHops: 3, timeout: 1.0) { report.add(event) }
        let answer = await service.traceRemotely(host: "127.0.0.1", maxHops: 3)

        #expect(requests.withLock { $0 } == 0)
        #expect(!report.isEmpty)
        #expect(report.offer == nil)
        if case .notSent = answer {} else { Issue.record("the tap wasn't refused") }
        let running = await service.isRunning
        #expect(running == false, "Trace to localhost should complete and set running to false")
    }
}
