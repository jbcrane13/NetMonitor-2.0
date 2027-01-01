import AppKit
import NetMonitorCore
import Synchronization
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// The Ping page as a user drives it, with results the test feeds one by one. Nothing is sent.
@Suite("Ping page", .serialized, .timeLimit(.minutes(2)))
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
            // One by one, as the app sends them, a second apart: the page scrolls once per frame, so a burst can end short of the last line (#1199).
            for number in 1 ... 20 {
                ping.send(PingResult(sequence: number, host: "192.0.2.7", ttl: 64, time: answers ? 5 : 0, isTimeout: !answers))
                if number < 20 || isPaused {
                    try await HostedWindow.waitUntil("the page has scrolled to result \(number)") { hosted.isInView("ping_row_\(number)") }
                }
            }
            ping.finish()
            try await HostedWindow.waitUntil("the run ends") { hosted.element("ping_button_clear") != nil }

            try await HostedWindow.waitUntil("the summary is in view") {
                hosted.isInView("ping_text_packets") && (!answers || hosted.isInView("ping_text_roundTrip"))
            }
            let loss = answers ? "20 received, 0.0% packet loss" : "0 received, 100.0% packet loss"
            #expect(hosted.text("ping_text_packets") == "20 packets transmitted, \(loss)")
            #expect(hosted.text("ping_text_roundTrip") == (answers ? "round-trip min/avg/max = 5.00/5.00/5.00 ms" : nil))
            #expect(try filledPixelsAtTheTopOfTheResults(hosted) == 0, "The chart's fill runs behind the results")
            try picture(hosted, "1176-\(answers ? "answered" : "silent")-\(isPaused ? "paused" : "at once")")
        }
    }

    @Test(arguments: [false, true], Array(1 ... 10))
    func theSummaryOfABurstIsInView(chartArrivesAtEnd: Bool, attempt: Int) async throws {
        try await withPage { hosted, ping in
            _ = hosted.element("ping_button_run")?.perform(NSSelectorFromString("accessibilityPerformPress"))
            try await HostedWindow.waitUntil("the run starts and the header is in view") {
                !ping.requests.isEmpty && hosted.isInView("ping_row_0")
            }
            func send(_ number: Int, answers: Bool) {
                ping.send(PingResult(sequence: number, host: "192.0.2.7", ttl: 64, time: answers ? 5 : 0, isTimeout: !answers))
            }
            if chartArrivesAtEnd {
                send(1, answers: true)
                try await HostedWindow.waitUntil("the first answer is in view") { hosted.isInView("ping_row_1") }
            }
            for number in (chartArrivesAtEnd ? 2 : 1) ... 20 { send(number, answers: chartArrivesAtEnd && number == 20) }
            ping.finish()

            let loss = chartArrivesAtEnd ? "2 received, 90.0% packet loss" : "0 received, 100.0% packet loss"
            try await HostedWindow.waitUntil("the run finishes and builds its packet-loss summary") {
                hosted.element("ping_button_clear") != nil && hosted.text("ping_text_packets") == "20 packets transmitted, \(loss)"
            }
            func find(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(find).first }
            let clip = try #require(hosted.window.contentView.flatMap(find)?.contentView)
            @MainActor func viewport() -> NSRect { hosted.window.convertToScreen(clip.convert(clip.bounds, to: nil)) }
            @MainActor func isVisible(_ identifier: String) -> Bool {
                let frame = hosted.frame(identifier)
                return !frame.isEmpty && frame.minY >= viewport().minY - 1 && frame.maxY <= viewport().maxY + 1
            }
            let shape = chartArrivesAtEnd ? "late-chart" : "timeouts"
            do {
                try await HostedWindow.waitUntil("the built summary is in the scroll viewport") {
                    isVisible("ping_text_packets") && (!chartArrivesAtEnd || isVisible("ping_text_roundTrip"))
                }
            } catch {
                let frame = hosted.frame("ping_text_packets")
                if !frame.isEmpty, frame.minY < viewport().minY - 1 { print("PING1211 clipped \(shape) \(attempt)") }
                try picture(hosted, "1211-\(shape)-\(attempt)-before")
                throw error
            }
            if attempt == 1 { try picture(hosted, "1211-\(shape)-visible") }
            print("PING1211 visible \(shape) \(attempt)")
        }
    }

    /// Pixels in the result list's top 40 points that differ from their own row's background, from the
    /// window's own drawing (#1187). The left edge is left of the text and the chart's fill; the right part
    /// is past the text and short of a scroll bar. No colour is assumed: that differs between Macs.
    private func filledPixelsAtTheTopOfTheResults(_ hosted: HostedWindow) throws -> Int {
        func find(_ view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(find).first }
        let view = try #require(hosted.window.contentView)
        let area = try #require(find(view))
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let rect = area.convert(area.bounds, to: nil)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let top = Int((view.bounds.height - rect.maxY) * scale)
        // All three channels: on a dark background blue fill barely changes red. A missing pixel fails.
        func channels(_ x: Int, _ y: Int) throws -> [CGFloat] {
            let color = try #require(bitmap.colorAt(x: x, y: y))
            return [color.redComponent, color.greenComponent, color.blueComponent]
        }
        let columns = Int((rect.minX + rect.width * 0.6) * scale) ..< Int((rect.maxX - 30) * scale)
        var filled = 0
        for y in top ..< top + Int(40 * scale) {
            let background = try channels(Int((rect.minX + 8) * scale), y)
            for x in columns where try zip(channels(x, y), background).contains(where: { abs($0 - $1) > 0.02 }) {
                filled += 1
            }
        }
        return filled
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
