import Foundation
import NetMonitorCore
import NetworkScanKit
import Testing
@testable import NetMonitor_iOS

/// #718, review round 6: a scan asked for outside the Map (Settings' Run Scan Now, the Shortcuts
/// intent) while an automatic scan runs is not reported as the caller's own.
@Suite("Scans asked for outside the Map")
@MainActor
struct DirectScanCallerTests {
    private let discovery = GatedDiscoveryService()

    @MainActor
    private final class Outcome {
        var value: RequestedScan?
    }

    /// Ends every scan until `requests` have returned, so a failing run ends too.
    private func end(_ requests: Task<Void, Never>...) async {
        let opener = Task {
            while !Task.isCancelled {
                discovery.endScan()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        for request in requests {
            await request.value
        }
        opener.cancel()
    }

    // MARK: - What a requested scan reports

    @Test(.timeLimit(.minutes(1))) func aScanAskedForDuringAnotherIsReportedAsNotStarted() async {
        let running = Task { await discovery.scanNetwork(profile: nil) }
        await waitUntil { discovery.isScanning }

        let outcome = await discovery.requestedScan(profile: nil)
        await end(running)

        #expect(outcome == .notStarted)
        #expect(discovery.scans.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aScanThatRunsToTheEndIsReportedAsCompleted() async {
        let outcome = Outcome()
        let asked = Task { outcome.value = await discovery.requestedScan(profile: nil) }
        await waitUntil { discovery.isScanning }
        discovery.endScan()
        await end(asked)

        #expect(outcome.value == .completed)
    }

    @Test(.timeLimit(.minutes(1))) func aDroppedScanIsReportedAsDropped() async {
        let outcome = Outcome()
        let asked = Task { outcome.value = await discovery.requestedScan(profile: nil) }
        await waitUntil { discovery.isScanning }
        discovery.endScan(dropped: true)
        await end(asked)

        #expect(outcome.value == .dropped)
    }

    @Test(.timeLimit(.minutes(1))) func aStoppedScanIsReportedAsNotStarted() async {
        let outcome = Outcome()
        let asked = Task { outcome.value = await discovery.requestedScan(profile: nil) }
        await waitUntil { discovery.isScanning }
        discovery.stopScan()
        await end(asked)

        #expect(outcome.value == .notStarted)
    }

    @Test func theIntentSaysWhenNoScanStarted() {
        #expect(ScanNetworkIntent.message(count: 7, outcome: .notStarted) == "A scan is already running. Try again when it finishes.")
        #expect(ScanNetworkIntent.message(count: 7, outcome: .dropped) == "The network changed during the scan, so nothing was saved. Try again.")
        #expect(ScanNetworkIntent.message(count: 4, outcome: .completed) == "Found 4 devices on your network.")
    }
}
