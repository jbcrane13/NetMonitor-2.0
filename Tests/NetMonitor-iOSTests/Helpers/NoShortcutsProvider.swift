@testable import NetMonitor_iOS

/// Never opens the Shortcuts app and has no reading, so the test's fake Wi-Fi service is asked (#968).
final class NoShortcutsProvider: ShortcutsWiFiProvider {
    override func fetchWiFiSignal(timeout: Double) async throws -> ShortcutsWiFiReading? { nil }
}
