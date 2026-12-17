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
        // Dropped because the network path changed while it ran (#628), or not started because
        // another scan was running (#718): the list showing is not this scan's.
        let outcome = await service.requestedScan(profile: network)
        let count = outcome != .completed ? 0 : await MainActor.run {
            Self.deviceCount(service.discoveredDevices, grouped: AppModelStore.sharedContainer().map(Self.groupedRows) ?? [])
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

    /// What the intent says for a requested scan's outcome.
    static func message(count: Int, outcome: RequestedScan) -> String {
        if outcome == .notStarted {
            return "A scan is already running. Try again when it finishes."
        }
        return message(count: count, dropped: outcome == .dropped)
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
