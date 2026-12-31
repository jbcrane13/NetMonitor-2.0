import AppKit
import NetMonitorCore
import SwiftUI
import Synchronization
import Testing
@testable import NetMonitor_macOS

/// The Traceroute page as a user drives it, with a trace the test feeds hop by hop: with Geo Trace
/// hidden it is the only route tool (#1083). Nothing is sent.
@Suite("Traceroute page", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct TracerouteToolPageTests {
    @Test func aTraceListsEachHopWithItsTimesAndASilentHop() async throws {
        try await withPage { hosted, trace in
            press("traceroute_button_run", in: hosted)
            try await HostedWindow.waitUntil("the trace starts") { !trace.requests.isEmpty }
            // The page's own hop limit, and the service's own time per probe.
            #expect(trace.requests == [FedTraceroute.Request(host: "route.example", maxHops: 30, timeout: nil)])

            trace.send(TracerouteHop(hopNumber: 1, ipAddress: "192.0.2.1", times: [2.1, 2.25]))
            trace.send(TracerouteHop(hopNumber: 2, isTimeout: true))
            trace.send(TracerouteHop(hopNumber: 3, ipAddress: "203.0.113.9", times: [31]))
            try await HostedWindow.waitUntil("the third hop is listed while the trace runs") { hosted.texts.contains("203.0.113.9") }
            #expect(hosted.element("traceroute_button_clear") == nil)

            trace.finish()
            try await HostedWindow.waitUntil("the trace finishes") { hosted.element("traceroute_button_clear") != nil }

            let texts = hosted.texts
            #expect(texts.contains("192.0.2.1"))
            #expect(texts.contains("2.10 ms  2.25 ms"))
            #expect(texts.contains("* * *"))
            #expect(texts.contains("31.00 ms"))
            #expect(texts.contains("2/3 hops completed"))
        }
    }

    @Test func stopEndsTheTraceAndKeepsWhatItFound() async throws {
        try await withPage { hosted, trace in
            press("traceroute_button_run", in: hosted)
            try await HostedWindow.waitUntil("the trace starts") { trace.requests.count == 1 }
            trace.send(TracerouteHop(hopNumber: 1, ipAddress: "192.0.2.1", times: [2.1]))
            try await HostedWindow.waitUntil("the first hop is listed") { hosted.texts.contains("192.0.2.1") }

            press("traceroute_button_run", in: hosted)

            // The service's own trace runs on until it is told to stop.
            try await HostedWindow.waitUntil("the service is told to stop") { trace.stops == 1 }
            try await HostedWindow.waitUntil("the page is ready again") { hosted.element("traceroute_button_clear") != nil }
            #expect(hosted.texts.contains("192.0.2.1"))
            #expect(hosted.texts.contains("1/1 hops completed"))
        }
    }

    private func press(_ identifier: String, in hosted: HostedWindow) {
        _ = hosted.element(identifier)?.perform(NSSelectorFromString("accessibilityPerformPress"))
    }

    /// The page with `route.example` filled in, as the last target used.
    private func withPage(_ body: (HostedWindow, FedTraceroute) async throws -> Void) async throws {
        let suite = "TracerouteToolPageTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set("route.example", forKey: "netmonitor.lastUsedTarget")
        HostedWindow.readTextAsAccessibility(true)
        let hosted = HostedWindow()
        let trace = FedTraceroute()
        defer {
            hosted.close()
            HostedWindow.readTextAsAccessibility(false)
            defaults.removePersistentDomain(forName: suite)
        }
        hosted.show(TracerouteToolView(service: trace).defaultAppStorage(defaults))
        // Trace stays disabled until the target has been filled in.
        try await HostedWindow.waitUntil("Trace is enabled") {
            hosted.element("traceroute_button_run")?.value(forKey: "accessibilityEnabled") as? Bool == true
        }
        try await body(hosted, trace)
    }
}

/// A trace whose hops the test sends.
private final class FedTraceroute: TracerouteServiceProtocol {
    struct Request: Equatable {
        let host: String
        let maxHops: Int?
        let timeout: TimeInterval?
    }

    private struct State {
        var requests: [Request] = []
        var stream: AsyncStream<TracerouteHop>.Continuation?
        var stops = 0
    }

    private let state = Mutex(State())

    var requests: [Request] { state.withLock { $0.requests } }
    var stops: Int { state.withLock { $0.stops } }

    func trace(host: String, maxHops: Int?, timeout: TimeInterval?) async -> AsyncStream<TracerouteHop> {
        let (stream, continuation) = AsyncStream.makeStream(of: TracerouteHop.self)
        state.withLock {
            $0.requests.append(Request(host: host, maxHops: maxHops, timeout: timeout))
            $0.stream = continuation
        }
        return stream
    }

    func stop() async {
        state.withLock { $0.stops += 1 }
        finish()
    }

    func send(_ hop: TracerouteHop) { state.withLock { $0.stream }?.yield(hop) }

    func finish() { state.withLock { $0.stream }?.finish() }
}
