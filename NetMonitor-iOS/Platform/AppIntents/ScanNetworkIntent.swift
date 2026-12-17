import AppIntents
import NetMonitorCore
import NetworkScanKit
import SwiftData

/// Siri/Shortcuts intent: scan the local network and return device count.
struct ScanNetworkIntent: AppIntent {
    static let title: LocalizedStringResource = "Scan My Network"
    // periphery:ignore
    static let description = IntentDescription(
        "Scan the local network and return the number of discovered devices.",
        categoryName: "Network Tools"
    )

    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        // The current network, so the devices are saved and listed under its ID (#582).
        let (service, network) = await MainActor.run { (DeviceDiscoveryService.shared, CurrentNetwork.detected()) }
        // This scan's own outcome and devices (#718): not the list showing, which is another scan's
        // when this one was dropped (#628), stopped, or not started because one was running.
        let outcome = await service.scan(profile: network)
        let count = await MainActor.run {
            outcome.finished.map { Self.deviceCount($0.devices, grouped: AppModelStore.sharedContainer().map(Self.groupedRows) ?? []) } ?? 0
        }
        return .result(value: count, dialog: IntentDialog(stringLiteral: Self.message(count: count, outcome: outcome)))
    }

    /// What the intent says: the count, or that a dropped scan saved nothing (#628).
    static func message(count: Int, dropped: Bool) -> String {
        if dropped {
            return "The network changed during the scan, so nothing was saved. Try again."
        }
        return count == 1 ? "Found 1 device on your network." : "Found \(count) devices on your network."
    }

    /// What the intent says for its scan's outcome.
    static func message(count: Int, outcome: ScanOutcome) -> String {
        switch outcome {
        case .finished: message(count: count, dropped: false)
        case .dropped: message(count: count, dropped: true)
        case .stopped: "The scan was stopped before it finished. Try again."
        case .notStarted: "A scan is already running. Try again when it finishes."
        }
    }

    /// The devices a scan found, a saved device answering on several interfaces once (#594).
    static func deviceCount(_ scan: [DiscoveredDevice], grouped: [LocalDevice]) -> Int {
        ScanDeviceGroups.onePerDevice(scan, grouped: grouped).count
    }

    @MainActor
    private static func groupedRows(in container: ModelContainer) -> [LocalDevice] {
        (try? ModelContext(container).fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.deviceGroupID != nil }))) ?? []
    }
}
