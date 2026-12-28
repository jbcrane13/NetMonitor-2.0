import Foundation
import NetMonitorCore
import NetworkScanKit

extension ScanPhaseID {
    static let vendorLookup = ScanPhaseID(rawValue: "vendorLookup")
}

/// Fills `vendor` for accumulator entries that have a MAC and no vendor yet.
///
/// `MACVendorLookupService` reads the app's own maker tables; nothing leaves the Mac (#992).
struct VendorLookupPhase: ScanPhase, Sendable {
    let id: ScanPhaseID = .vendorLookup
    let displayName = "Looking up vendors…"
    let weight: Double
    let timeout: Duration?

    private let service: MACVendorLookupService
    /// Matches the retired `resolveDeviceVendors`'s sliding-window cap.
    private let maxConcurrentLookups: Int

    init(
        service: MACVendorLookupService,
        weight: Double = 0.05,
        maxConcurrentLookups: Int = 5,
        timeout: Duration? = .seconds(45)
    ) {
        self.service = service
        self.weight = weight
        self.maxConcurrentLookups = maxConcurrentLookups
        self.timeout = timeout
    }

    func execute(
        context: ScanContext,
        accumulator: ScanAccumulator,
        onProgress: @Sendable (Double) async -> Void
    ) async {
        guard !Task.isCancelled else { return }
        await onProgress(0.0)

        let devices = await accumulator.snapshot()
        let candidates = devices.filter { device in
            guard let mac = device.macAddress, !mac.isEmpty else { return false }
            return device.vendor == nil || device.vendor?.isEmpty == true
        }
        guard !candidates.isEmpty else {
            await onProgress(1.0)
            return
        }

        let total = candidates.count
        var completed = 0
        let service = self.service

        await forEachBounded(candidates, limit: maxConcurrentLookups, operation: { device -> (String, String?) in
            let mac = device.macAddress ?? ""
            let vendor = await service.lookupVendorEnhanced(macAddress: mac)
            return (device.ipAddress, vendor)
        }, onResult: { ip, vendor in
            completed += 1
            if let vendor, !vendor.isEmpty {
                await accumulator.upsert(DiscoveredDevice(
                    ipAddress: ip,
                    hostname: nil,
                    vendor: vendor,
                    macAddress: nil,
                    latency: nil,
                    discoveredAt: Date(),
                    source: .local
                ), confirmsPresence: false) // a vendor lookup says nothing about presence (#378)
            }
            await onProgress(Double(completed) / Double(max(total, 1)))
        })

        await onProgress(1.0)
    }
}
