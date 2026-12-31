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

            trace.send(.ended(.target))
            trace.finish()
            try await HostedWindow.waitUntil("the trace finishes") { hosted.element("traceroute_button_clear") != nil }

            let texts = hosted.texts
            #expect(texts.contains("192.0.2.1"))
            #expect(texts.contains("2.10 ms  2.25 ms"))
            #expect(texts.contains("* * *"))
            #expect(texts.contains("31.00 ms"))
            #expect(texts.contains("2/3 hops completed"))
            #expect(hosted.element("traceroute_image_completed") != nil)

            // More rows than a small window fits, most of them silent: one line for those, in view, and nothing says that the trace is complete.
            hosted.window.setContentSize(NSSize(width: 1000, height: 548))
            press("traceroute_button_run", in: hosted)
            try await HostedWindow.waitUntil("the next trace") { trace.requests.count == 2 }
            for number in 1 ... 63 { trace.send(TracerouteHop(hopNumber: number, times: number <= 12 ? [2] : [], isTimeout: number > 12)) }
            // The last one on its own, as a trace finds it: the page scrolls once per frame, so a burst can end short of the last row.
            try await HostedWindow.waitUntil("the other rows") { hosted.element("traceroute_row_63") != nil }
            trace.send(TracerouteHop(hopNumber: 64, isTimeout: true))
            try await HostedWindow.waitUntil("the page has scrolled to the last row") { isInView("traceroute_row_64", in: hosted) }
            trace.finish()
            try await HostedWindow.waitUntil("the silent end") { hosted.texts.contains("12/64 hops completed") }
            try await HostedWindow.waitUntil("the line is in view") { isInView("traceroute_text_unknown", in: hosted) }
            #expect(hosted.text("traceroute_text_unknown") == "No reply after hop 12")
            #expect(hosted.element("traceroute_image_completed") == nil)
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
            // The hop that answered isn't known to be the target.
            #expect(hosted.element("traceroute_image_completed") == nil)
        }
    }

    /// What comes when a long trace ends, the Explain strip and the line about Max Hops, must not hide its last line (#1170, #1172).
    @Test(arguments: [true, false], [TraceEnd.target, .hopLimit(30)])
    func theEndOfALongTraceIsInView(hasStrip: Bool, end: TraceEnd) async throws {
        try await withPage(hasStrip ? FixedAnswerInsightService(answer: "") : UnavailableInsightService()) { hosted, trace in
            hosted.window.setContentSize(NSSize(width: 1000, height: 548))
            let isTarget = end == .target
            // The end comes once the page has scrolled to the last hop, and then right behind it, as the app sends it.
            for isPaused in [true, false] {
                press("traceroute_button_run", in: hosted)
                try await HostedWindow.waitUntil("the trace starts") {
                    trace.requests.count == (isPaused ? 1 : 2) && hosted.element("traceroute_button_clear") == nil
                }
                for number in 1 ... 29 { trace.send(TracerouteHop(hopNumber: number, ipAddress: "192.0.2.\(number)", times: [5])) }
                try await HostedWindow.waitUntil("the other rows") { hosted.element("traceroute_row_29") != nil }
                trace.send(TracerouteHop(hopNumber: 30, ipAddress: "192.0.2.30", times: [5]))
                if isPaused {
                    try await HostedWindow.waitUntil("the page has scrolled to the last hop") { isInView("traceroute_row_30", in: hosted) }
                }
                trace.send(.ended(end))
                trace.finish()

                // The last hop was in view before the end: only what comes with the end says that it is over.
                try await HostedWindow.waitUntil("the end, with all that comes with it") {
                    hosted.element("traceroute_button_clear") != nil
                        && (hosted.element("traceroute_insight_card") != nil) == hasStrip
                        && (hosted.element("traceroute_text_unknown") == nil) == isTarget
                }
                try await HostedWindow.waitUntil("the last line is in view") {
                    isInView(isTarget ? "traceroute_row_30" : "traceroute_text_unknown", in: hosted)
                }
                #expect(hosted.text("traceroute_text_unknown") == (isTarget ? nil : "Stopped at Max Hops (30) before the target answered."))
                #expect((hosted.element("traceroute_image_completed") != nil) == isTarget)
                try picture(hosted, "1170-\(isTarget ? "target" : "limit")-\(hasStrip ? "strip" : "plain")-\(isPaused ? "paused" : "at once")")
            }
        }
    }

    /// The window's own contents, drawn by the window: nothing else on the screen is read.
    private func picture(_ hosted: HostedWindow, _ name: String) throws {
        let view = try #require(hosted.window.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try Attachment.record(Array(#require(bitmap.representation(using: .png, properties: [:]))), named: "\(name).png")
    }

    /// A trace that found no route, then the click on "Trace from another server" (#811).
    private func ask(_ hosted: HostedWindow, _ trace: FedTraceroute, isSilent: Bool = false) async throws {
        press("traceroute_button_run", in: hosted)
        try await HostedWindow.waitUntil("the trace starts") { trace.requests.count == 1 }
        if isSilent { trace.send(.ended(.hopLimit(30))) }
        trace.send(.routeUnknown(responseTime: isSilent ? nil : 4, canAskRemote: true))
        trace.finish()
        try await HostedWindow.waitUntil("offer") { hosted.texts.contains("Route unknown") && hosted.element("traceroute_button_askRemote") != nil }
        let reason = isSilent ? "Stopped at Max Hops (30) before the target answered." : "route.example is reachable. It answered in 4 ms."
        #expect(hosted.text("traceroute_text_unknown") == "This device couldn't trace the route.\n\(reason)")
        let offer = "check-host.net will receive the name or address you typed: route.example"
        #expect(hosted.text("traceroute_text_offer") == offer)
        #expect(hosted.text("traceroute_button_askRemote") == "Trace from another server. \(offer)")
        // On screen, y grows upwards.
        #expect(frame("traceroute_text_offer", in: hosted).minY > frame("traceroute_button_askRemote", in: hosted).maxY)
        #expect(trace.asked.isEmpty)
        press("traceroute_button_askRemote", in: hosted)
        try await HostedWindow.waitUntil("the request") { !trace.asked.isEmpty }
    }

    /// More rows than fit: who traced them stays on screen above. The silent one at the end counts, too.
    @Test func theAnswerIsShownAsAnotherServersRoute() async throws {
        try await withPage { hosted, trace in
            try await ask(hosted, trace)
            trace.answerFromVienna(rows: 60)
            try await HostedWindow.waitUntil("who traced it") { hosted.element("traceroute_text_origin") != nil }

            #expect(trace.asked == ["route.example"])
            #expect(hosted.text("traceroute_text_origin") == "Traced by check-host.net from Vienna, Austria, not from this device.")
            #expect(isInView("traceroute_text_origin", in: hosted))
            #expect(Set(["Route to route.example", "203.0.113.1", "61 hops from Vienna, Austria"]).isSubset(of: hosted.texts))
        }
    }

    /// Its rows don't fit, and the Explain strip takes room, too (#1172).
    @Test func anotherServersCutRouteSaysSoInView() async throws {
        try await withPage(FixedAnswerInsightService(answer: "")) { hosted, trace in
            hosted.window.setContentSize(NSSize(width: 1000, height: 548))
            try await ask(hosted, trace, isSilent: true)
            let route = (1 ... 30).map { TracerouteHop(hopNumber: $0, ipAddress: "203.0.113.\($0)", times: [31]) }
            trace.answer(.route(route, place: "Vienna, Austria", end: .hopLimit(30)))
            try await HostedWindow.waitUntil("the strip") { hosted.element("traceroute_insight_card") != nil }
            try picture(hosted, "1170-another server")
            #expect(hosted.text("traceroute_text_unknown") == "Hops after 30 aren't shown (Max Hops).")
            try await HostedWindow.waitUntil("who traced it, and that it was cut") {
                isInView("traceroute_text_origin", in: hosted) && isInView("traceroute_text_unknown", in: hosted)
            }
        }
    }

    @Test func aTargetThatMayBeLocalByThenWasNotSent() async throws {
        try await withPage { hosted, trace in
            try await ask(hosted, trace)
            trace.answer(.notSent)
            try await HostedWindow.waitUntil("the request ends") { hosted.text("traceroute_text_unknown")?.hasPrefix("Asking") == false }

            #expect(hosted.text("traceroute_text_unknown")?.hasSuffix("\nNothing was sent. This address may be on your own network.") == true)
            #expect(hosted.element("traceroute_button_askRemote") == nil)
            #expect(hosted.element("traceroute_text_offer") == nil)
        }
    }

    /// "new trace" is Return in the host field, which stays open while another server is asked.
    @Test(arguments: ["stop", "new trace", "clear", "leave"])
    func aRequestTheUserEndedShowsNothing(ending: String) async throws {
        try await withPage { hosted, trace in
            try await ask(hosted, trace)
            switch ending {
            case "clear": press("traceroute_button_clear", in: hosted)
            case "leave": hosted.show(Text("Another page"))
            case "new trace":
                hosted.window.makeFirstResponder(hosted.textField)
                (hosted.window.firstResponder as? NSTextView)?.insertNewline(nil)
                try await HostedWindow.waitUntil("the new trace") { trace.requests.count == 2 }
            default: press("traceroute_button_run", in: hosted)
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

    private func frame(_ identifier: String, in hosted: HostedWindow) -> NSRect {
        hosted.element(identifier)?.value(forKey: "accessibilityFrame") as? NSRect ?? .zero
    }

    /// Whether it is in the scroll area. Being in the window isn't enough: a hidden line can lie behind the footer (#811).
    private func isInView(_ identifier: String, in hosted: HostedWindow) -> Bool {
        func find(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(find).first }
        guard hosted.element(identifier) != nil, let area = hosted.window.contentView.flatMap(find) else { return false }
        return hosted.window.convertToScreen(area.convert(area.bounds, to: nil)).contains(frame(identifier, in: hosted))
    }

    /// The page with `route.example` filled in, as the last target used.
    private func withPage(
        _ insight: any InsightServiceProtocol = InsightService.shared, _ body: (HostedWindow, FedTraceroute) async throws -> Void
    ) async throws {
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
        var page = TracerouteToolView(service: trace)
        page.insightService = insight
        hosted.show(page.defaultAppStorage(defaults))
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
    @MainActor func traceRemotely(host: String, maxHops: Int) async -> RemoteTrace {
        let answer = await withCheckedContinuation { answer in
            state.withLock { ($0.asked, $0.answer) = ($0.asked + [host], answer) }
        }
        state.withLock { $0.wasEnded = Task.isCancelled }
        return answer
    }

    func answerFromVienna(rows: Int = 1) {
        let route = (1 ... rows).map { TracerouteHop(hopNumber: $0, ipAddress: "203.0.113.\($0)", times: [31]) }
        answer(.route(route + [TracerouteHop(hopNumber: rows + 1, isTimeout: true)], place: "Vienna, Austria"))
    }

    func answer(_ answer: RemoteTrace) { state.withLock { $0.answer }?.resume(returning: answer) }

    func stop() async { finish() }

    func send(_ hop: TracerouteHop) { send(.hop(hop)) }

    func send(_ event: TraceEvent) { state.withLock { $0.stream }?.yield(event) }

    func finish() { state.withLock { $0.stream }?.finish() }
}
