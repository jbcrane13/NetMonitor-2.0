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
        var value: ScanOutcome?

        var name: String {
            switch value {
            case .finished: "finished"
            case .dropped: "dropped"
            case .stopped: "stopped"
            case .notStarted: "notStarted"
            case nil: "none"
            }
        }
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

        let outcome = Outcome()
        outcome.value = await discovery.scan(profile: nil)
        await end(running)

        #expect(outcome.name == "notStarted")
        #expect(discovery.scans.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aScanThatRunsToTheEndIsReportedAsFinished() async {
        let outcome = Outcome()
        let asked = Task { outcome.value = await discovery.scan(profile: nil) }
        await waitUntil { discovery.isScanning }
        discovery.endScan()
        await end(asked)

        #expect(outcome.name == "finished")
    }

    @Test(.timeLimit(.minutes(1))) func aDroppedScanIsReportedAsDropped() async {
        let outcome = Outcome()
        let asked = Task { outcome.value = await discovery.scan(profile: nil) }
        await waitUntil { discovery.isScanning }
        discovery.endScan(dropped: true)
        await end(asked)

        #expect(outcome.name == "dropped")
    }

    @Test(.timeLimit(.minutes(1))) func aStoppedScanIsReportedAsStopped() async {
        let outcome = Outcome()
        let asked = Task { outcome.value = await discovery.scan(profile: nil) }
        await waitUntil { discovery.isScanning }
        discovery.stopScan()
        await end(asked)

        #expect(outcome.name == "stopped")
    }

    @Test func theIntentSaysWhatBecameOfItsScan() {
        let finished = ScanOutcome.finished(FinishedScan(date: Date(), token: nil, devices: []))
        #expect(ScanNetworkIntent.message(count: 7, outcome: .notStarted) == "A scan is already running. Try again when it finishes.")
        #expect(ScanNetworkIntent.message(count: 7, outcome: .stopped) == "The scan was stopped before it finished. Try again.")
        #expect(ScanNetworkIntent.message(count: 7, outcome: .dropped) == "The network changed during the scan, so nothing was saved. Try again.")
        #expect(ScanNetworkIntent.message(count: 4, outcome: finished) == "Found 4 devices on your network.")
    }

    /// The intent counts its own scan's devices, not the list showing, which a later scan may own.
    @Test(.timeLimit(.minutes(1))) func aFinishedScansOutcomeCarriesItsOwnDevices() async {
        let office = NetworkProfile(
            id: UUID(), interfaceName: "manual", ipAddress: "172.16.1.7",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xAC10_0100, broadcastAddress: 0xAC10_01FF, interfaceAddress: 0xAC10_0107, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi, name: "Office", gatewayIP: "172.16.1.1", subnet: "172.16.1.0/24", isLocal: false, discoveryMethod: .manual
        )
        discovery.results[office.id] = [DiscoveredDevice(ipAddress: "172.16.1.20", latency: 1, discoveredAt: Date())]
        let outcome = Outcome()
        let asked = Task { outcome.value = await discovery.scan(profile: office) }
        await waitUntil { discovery.isScanning }
        discovery.endScan()
        await end(asked)
        // Another scan publishes after it.
        discovery.discoveredDevices = []

        #expect(outcome.value?.finished?.devices.map(\.ipAddress) == ["172.16.1.20"])
    }
}
