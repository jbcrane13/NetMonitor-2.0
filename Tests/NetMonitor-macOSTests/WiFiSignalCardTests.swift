import Foundation
import Synchronization
import Testing
@testable import NetMonitor_macOS

/// Counts the card's readings and answers with made-up values, also when the page has gone meanwhile, as the real one does.
private final class CountedReadings: Sendable {
    /// Slow readings last ten minutes, so in a test they end only when they are cancelled.
    struct Counts { var isSlow: Bool, started = 0, underWay = 0, slow = 0, mostAtOnce = 0 }

    let counts: Mutex<Counts>
    var now: Counts { counts.withLock { $0 } }

    init(slow: Bool) { counts = Mutex(Counts(isSlow: slow)) }

    func read() async -> ConnectionInfo {
        let isSlow = counts.withLock {
            $0.started += 1
            $0.underWay += 1
            $0.slow += $0.isSlow ? 1 : 0
            $0.mostAtOnce = max($0.mostAtOnce, $0.underWay)
            return $0.isSlow
        }
        try? await Task.sleep(for: isSlow ? .seconds(600) : .milliseconds(5))
        counts.withLock { ($0.underWay, $0.slow) = ($0.underWay - 1, $0.slow - (isSlow ? 1 : 0)) }
        return ConnectionInfo(connectionType: .wifi, ssid: nil, bssid: nil, signalStrength: -50, channel: nil, linkSpeed: nil, interfaceName: "en0")
    }
}

/// The dashboard's Wi-Fi card in a window. Only the card holds the stand-in: once that is freed, nothing can read (#1209).
@Suite("Wi-Fi signal card", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct WiFiSignalCardTests {
    private let hosted = HostedWindow()

    @Test func leavingDuringTheFirstReadingStartsNoLoop() async throws {
        defer { hosted.close() }
        weak var readings = showCard(slow: true)
        try await HostedWindow.waitUntil("the first reading is under way") { readings?.now.slow == 1 }
        hosted.window.contentView = nil
        defer { #expect((readings?.now.started ?? 1) == 1, "no further reading") }
        try await HostedWindow.waitUntil("the card is freed") { readings == nil }
    }

    @Test func theReadingRepeatsUntilTheButtonOrLeavingStopsIt() async throws {
        defer { hosted.close() }
        weak var readings = showCard(slow: false)
        let button = "wifiSignal_button_toggle", press = NSSelectorFromString("accessibilityPerformPress")
        try await HostedWindow.waitUntil("the reading repeats") { (readings?.now.started ?? 0) >= 6 }
        readings?.counts.withLock { $0.isSlow = true }
        try await HostedWindow.waitUntil("a slow reading is under way") { readings?.now.slow == 1 }
        _ = hosted.element(button)?.perform(press)
        try await HostedWindow.waitUntil("the button stops it") { readings?.now.slow == 0 }

        readings?.counts.withLock { $0.isSlow = false }
        let stopped = try #require(readings?.now.started)
        _ = hosted.element(button)?.perform(press)
        try await HostedWindow.waitUntil("the button starts it again") { (readings?.now.started ?? 0) >= stopped + 6 }
        #expect(readings?.now.mostAtOnce == 1, "one loop")
        hosted.window.contentView = nil
        try await HostedWindow.waitUntil("the card is freed") { readings == nil }
    }

    private func showCard(slow: Bool) -> CountedReadings {
        let readings = CountedReadings(slow: slow)
        hosted.show(WiFiSignalCard(interval: .milliseconds(5), reading: readings.read))
        return readings
    }
}
