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

            try await HostedWindow.waitUntil("the trace has been ended") { trace.isOver }
            try await HostedWindow.waitUntil("the page is ready again") { hosted.element("traceroute_button_clear") != nil }
            #expect(hosted.texts.contains("192.0.2.1"))
            #expect(hosted.texts.contains("1/1 hops completed"))
        }
    }

    /// A trace that found no route, then the click on "Trace from another server" (#811).
    private func ask(_ hosted: HostedWindow, _ trace: FedTraceroute) async throws {
        press("traceroute_button_run", in: hosted)
        try await HostedWindow.waitUntil("the trace starts") { trace.requests.count == 1 }
        trace.send(.routeUnknown(responseTime: 4, canAskRemote: true))
        trace.finish()
        try await HostedWindow.waitUntil("the offer") { hosted.element("traceroute_button_askRemote") != nil }
        #expect(hosted.text("traceroute_text_unknown") == "This device couldn't trace the route.\nroute.example is reachable. It answered in 4 ms.")
        #expect(hosted.text("traceroute_text_offer")?.hasSuffix(": route.example") == true)
        #expect(hosted.texts.contains("Route unknown"))
        #expect(trace.asked.isEmpty)
        press("traceroute_button_askRemote", in: hosted)
        try await HostedWindow.waitUntil("the request") { !trace.asked.isEmpty }
    }

    @Test func theAnswerIsShownAsAnotherServersRoute() async throws {
        try await withPage { hosted, trace in
            try await ask(hosted, trace)
            trace.answerFromVienna()
            try await HostedWindow.waitUntil("who traced it") { hosted.element("traceroute_text_origin") != nil }

            #expect(trace.asked == ["route.example"])
            #expect(hosted.text("traceroute_text_origin") == "Traced by check-host.net from Vienna, Austria, not from this device.")
            #expect(Set(["203.0.113.9", "1 hop from Vienna, Austria"]).isSubset(of: hosted.texts))
            #expect(hosted.element("traceroute_text_unknown") == nil)
        }
    }

    @Test(arguments: ["stop", "new trace", "clear", "leave"])
    func aRequestTheUserEndedShowsNothing(ending: String) async throws {
        try await withPage { hosted, trace in
            try await ask(hosted, trace)
            switch ending {
            case "clear": press("traceroute_button_clear", in: hosted)
            case "leave": hosted.show(Text("Another page"))
            default: press("traceroute_button_run", in: hosted)
            }
            if ending == "new trace" {
                try await HostedWindow.waitUntil("the offer is back") { hosted.element("traceroute_button_askRemote") != nil }
                press("traceroute_button_run", in: hosted)
                try await HostedWindow.waitUntil("the new trace") { trace.requests.count == 2 }
            }
            try await HostedWindow.waitUntil("nothing is asked") { hosted.text("traceroute_text_unknown")?.hasPrefix("Asking") != true }
            trace.answerFromVienna()
            try await HostedWindow.waitUntil("the late answer") { trace.wasEnded != nil }

            #expect(trace.wasEnded == true)
            #expect(hosted.element("traceroute_text_origin") == nil)
            #expect((hosted.element("traceroute_button_askRemote") != nil) == (ending == "stop"))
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
        var stream: AsyncStream<TraceEvent>.Continuation?
        var isOver = false
        var asked: [String] = []
        var answer: CheckedContinuation<RemoteTrace, Never>?
        var wasEnded: Bool?
    }

    private let state = Mutex(State())

    var requests: [Request] { state.withLock { $0.requests } }
    var isOver: Bool { state.withLock { $0.isOver } }

    func trace(host: String, maxHops: Int?, timeout: TimeInterval?) async -> AsyncStream<TraceEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: TraceEvent.self)
        continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.isOver = true } }
        state.withLock {
            $0.requests.append(Request(host: host, maxHops: maxHops, timeout: timeout))
            $0.stream = continuation
        }
        return stream
    }

    /// The hosts another server was asked about, and whether the request had been ended when its answer came.
    var asked: [String] { state.withLock { $0.asked } }
    var wasEnded: Bool? { state.withLock { $0.wasEnded } }

    /// Answers when the test says so, also once it was cancelled: no answer can come later.
    @MainActor func traceRemotely(host: String, maxHops: Int?) async -> RemoteTrace {
        let answer = await withCheckedContinuation { answer in
            state.withLock { ($0.asked, $0.answer) = ($0.asked + [host], answer) }
        }
        state.withLock { $0.wasEnded = Task.isCancelled }
        return answer
    }

    func answerFromVienna() {
        let route = [TracerouteHop(hopNumber: 1, ipAddress: "203.0.113.9", times: [31])]
        state.withLock { $0.answer }?.resume(returning: .route(route, place: "Vienna, Austria"))
    }

    func stop() async { finish() }

    func send(_ hop: TracerouteHop) { send(.hop(hop)) }

    func send(_ event: TraceEvent) { state.withLock { $0.stream }?.yield(event) }

    func finish() { state.withLock { $0.stream }?.finish() }
}
