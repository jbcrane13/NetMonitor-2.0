import AppKit
import NetMonitorCore
import Synchronization
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// The Ping page as a user drives it, with results the test feeds one by one. Nothing is sent.
@Suite("Ping page", .serialized, .timeLimit(.minutes(10)))
@MainActor
struct PingToolPageTests {
    /// A run longer than the window ends with its summary, which must not stay below the last result, out of view (#1176).
    /// The end comes once the page has scrolled to the last result, or right behind it.
    @Test(arguments: [true, false], [true, false])
    func theSummaryOfALongRunIsInView(answers: Bool, isPaused: Bool) async throws {
        try await withPage { hosted, ping in
            _ = hosted.element("ping_button_run")?.perform(NSSelectorFromString("accessibilityPerformPress"))
            try await HostedWindow.waitUntil("the run starts") { !ping.requests.isEmpty }
            #expect(ping.requests == ["192.0.2.7, 20 times"])
            for number in 1 ... 20 {
                ping.send(PingResult(sequence: number, host: "192.0.2.7", ttl: 64, time: answers ? 5 : 0, isTimeout: !answers))
            }
            if isPaused {
                try await HostedWindow.waitUntil("the page has scrolled to the last result") { hosted.isInView("ping_row_20") }
            }
            ping.finish()
            try await HostedWindow.waitUntil("the run ends") { hosted.element("ping_button_clear") != nil }

            try await HostedWindow.waitUntil("the summary is in view") {
                hosted.isInView("ping_text_packets") && (!answers || hosted.isInView("ping_text_roundTrip"))
            }
            let loss = answers ? "20 received, 0.0% packet loss" : "0 received, 100.0% packet loss"
            #expect(hosted.text("ping_text_packets") == "20 packets transmitted, \(loss)")
            #expect(hosted.text("ping_text_roundTrip") == (answers ? "round-trip min/avg/max = 5.00/5.00/5.00 ms" : nil))
            try picture(hosted, "1176-\(answers ? "answered" : "silent")-\(isPaused ? "paused" : "at once")")
        }
    }

    /// #1199, measuring only, never merged: how often the page doesn't scroll to its end, for runs without an answered ping.
    /// `spaced`: each result once the one before is in view, then the last result and the end together, as the app sends them.
    /// `burst`: all at once.
    @Test(arguments: ["spaced", "burst"])
    func measureTheScroll(shape: String) async throws {
        var misses = 0
        var lateRows = 0
        for round in 1 ... 50 {
            mark("begin \(shape) \(round)")
            try await withPage { hosted, ping in
                @MainActor func isTrue(within seconds: Int, _ condition: @MainActor () -> Bool) async throws -> Bool {
                    let end = ContinuousClock.now + .seconds(seconds)
                    while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
                    return condition()
                }
                _ = hosted.element("ping_button_run")?.perform(NSSelectorFromString("accessibilityPerformPress"))
                try await HostedWindow.waitUntil("the run starts") { !ping.requests.isEmpty }
                for number in 1 ... 20 {
                    ping.send(PingResult(sequence: number, host: "192.0.2.7", ttl: 64, time: 0, isTimeout: true))
                    if shape == "spaced", number < 20, try await !isTrue(within: 5, { hosted.isInView("ping_row_\(number)") }) {
                        lateRows += 1
                        mark("row \(number) not in view; \(position(hosted))")
                    }
                }
                ping.finish()
                try await HostedWindow.waitUntil("the run ends") { hosted.element("ping_button_clear") != nil }
                let start = ContinuousClock.now
                let isSeen = try await isTrue(within: 5) { hosted.isInView("ping_text_packets") }
                if !isSeen { misses += 1 }
                mark("\(isSeen ? "seen" : "MISS") \(shape) \(round) after \(ContinuousClock.now - start); \(position(hosted))")
            }
        }
        mark("TOTAL \(shape): \(misses) of 50 missed, \(lateRows) rows not in view")
    }

    private func mark(_ text: String) {
        print("M1199 \(text)")
        fflush(stdout)
    }

    private func position(_ hosted: HostedWindow) -> String {
        func find(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(find).first }
        guard let area = hosted.window.contentView.flatMap(find), let content = area.documentView else { return "no scroll area" }
        let last = (0 ... 20).last { hosted.element("ping_row_\($0)") != nil } ?? -1
        return "shows \(Int(area.documentVisibleRect.minY))-\(Int(area.documentVisibleRect.maxY)) of \(Int(content.frame.height)), "
            + "last row built \(last), summary built \(hosted.element("ping_text_packets") != nil)"
    }

    /// The window's own contents, drawn by the window: nothing else on the screen is read.
    private func picture(_ hosted: HostedWindow, _ name: String) throws {
        let view = try #require(hosted.window.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try Attachment.record(Array(#require(bitmap.representation(using: .png, properties: [:]))), named: "\(name).png")
    }

    /// The page with a made-up address filled in, as the last target used, in a small window.
    private func withPage(_ body: (HostedWindow, FedPing) async throws -> Void) async throws {
        let suite = "PingToolPageTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set("192.0.2.7", forKey: "netmonitor.lastUsedTarget")
        HostedWindow.readTextAsAccessibility(true)
        let hosted = HostedWindow()
        let ping = FedPing()
        defer {
            hosted.close()
            HostedWindow.readTextAsAccessibility(false)
            defaults.removePersistentDomain(forName: suite)
        }
        hosted.show(PingToolView(service: ping).defaultAppStorage(defaults))
        hosted.window.setContentSize(NSSize(width: 1000, height: 548))
        try await HostedWindow.waitUntil("Run is enabled") {
            hosted.element("ping_button_run")?.value(forKey: "accessibilityEnabled") as? Bool == true
        }
        try await body(hosted, ping)
    }
}

/// A ping whose results the test sends.
private final class FedPing: PingServiceProtocol {
    private let state = Mutex<(requests: [String], stream: AsyncStream<PingResult>.Continuation?)>(([], nil))
    var requests: [String] { state.withLock { $0.requests } }

    func ping(host: String, count: Int, timeout: TimeInterval) async -> AsyncStream<PingResult> {
        let (stream, continuation) = AsyncStream.makeStream(of: PingResult.self)
        state.withLock { $0 = ($0.requests + ["\(host), \(count) times"], continuation) }
        return stream
    }

    /// The app's own arithmetic.
    func calculateStatistics(_ results: [PingResult], requestedCount: Int?) async -> PingStatistics? {
        await PingService().calculateStatistics(results, requestedCount: requestedCount)
    }

    func stop() async { finish() }
    func send(_ result: PingResult) { state.withLock { $0.stream }?.yield(result) }
    func finish() { state.withLock { $0.stream }?.finish() }
}
