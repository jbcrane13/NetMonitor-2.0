import Foundation
import Synchronization
import Testing
@testable import NetMonitor_macOS

/// Counts the card's readings and answers with made-up values, also when the page has gone meanwhile, as the real one does.
private final class CountedReadings: Sendable {
    /// Slow readings last ten minutes, so in a test they end only when they are cancelled.
    struct Counts { var isSlow: Bool, signal = -50, started = 0, underWay = 0, slow = 0, mostAtOnce = 0 }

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
        return ConnectionInfo(
            connectionType: .wifi, ssid: nil, bssid: nil, signalStrength: now.signal, channel: nil, linkSpeed: nil, interfaceName: "en0"
        )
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
        HostedWindow.readTextAsAccessibility(true) // Without it the button is found only after another suite asked (#1234).
        defer {
            hosted.close()
            HostedWindow.readTextAsAccessibility(false)
        }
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

    /// macOS gives 0 dBm while Wi-Fi is on but hasn't joined a network (#1234).
    @Test func zeroIsNoWiFiUntilTheMacJoinsOne() async throws {
        hosted.window.setContentSize(NSSize(width: 340, height: 170))
        HostedWindow.readTextAsAccessibility(true)
        defer {
            hosted.close()
            HostedWindow.readTextAsAccessibility(false)
        }
        let readings = CountedReadings(slow: false)
        readings.counts.withLock { $0.signal = 0 }
        hosted.show(WiFiSignalCard(interval: .milliseconds(5), reading: readings.read))
        try await HostedWindow.waitUntil("the card says No WiFi") { hosted.texts.contains("No WiFi") }
        #expect(!hosted.texts.contains("Excellent"))
        hosted.savePicture("1234-card-not-joined")
        readings.counts.withLock { $0.signal = -65 }
        try await HostedWindow.waitUntil("the signal and an average show by themselves") {
            hosted.texts.contains("-65") && hosted.texts.contains { $0.hasPrefix("Avg ") }
        }
        #expect(hosted.texts.contains("Avg -65"), "the zeros don't count")
        hosted.savePicture("1234-card-joined")
        readings.counts.withLock { $0.signal = 0 }
        try await HostedWindow.waitUntil("the card says No WiFi again") { hosted.texts.contains("No WiFi") }
    }

    private func showCard(slow: Bool) -> CountedReadings {
        let readings = CountedReadings(slow: slow)
        hosted.show(WiFiSignalCard(interval: .milliseconds(5), reading: readings.read))
        return readings
    }
}
