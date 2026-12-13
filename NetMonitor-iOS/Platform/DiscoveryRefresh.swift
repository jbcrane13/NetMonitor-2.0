import Foundation
import NetMonitorCore

/// When the iPhone refreshes device discovery by itself (#718): at a cold launch and on every return
/// from the background whatever the last scan's age, and on entering the Map when no scan has
/// completed or the last one is at least five minutes old. The scan is of the network the phone is
/// on, as the Tools and background scans are.
///
/// Overlapping requests share one scan. The discovery service ignores a scan asked for while one
/// runs, so a request waits for the running scan instead of asking into it; a return from the
/// background during a scan gets one more scan after it, because the resume drops the running one
/// (#628).
@MainActor
final class DiscoveryRefresh {
    enum Trigger {
        case launch
        case foregroundReturn
        case mapEntry
    }

    /// The age at which a completed scan no longer excuses a Map entry.
    static let staleAfter: TimeInterval = 5 * 60

    private let discovery: any DeviceDiscoveryServiceProtocol
    private let network: @MainActor () -> NetworkProfile?
    private let now: () -> Date
    private let willScan: @MainActor () -> Void
    /// The scans being run for the requests made so far.
    private var worker: Task<Void, Never>?
    /// A return from the background arrived while `worker` was scanning.
    private var scansAgain = false

    /// - Parameters:
    ///   - network: the network to scan; nil scans the subnet the phone detects.
    ///   - willScan: called right before each scan starts.
    init(
        discovery: any DeviceDiscoveryServiceProtocol,
        network: @escaping @MainActor () -> NetworkProfile? = { CurrentNetwork.detected() },
        now: @escaping () -> Date = Date.init,
        willScan: @escaping @MainActor () -> Void = {}
    ) {
        self.discovery = discovery
        self.network = network
        self.now = now
        self.willScan = willScan
    }

    /// Whether a return from the background may start its scan: never without a store, nor before
    /// onboarding has asked for local network access (the scan would raise that prompt first). Under
    /// a UI test only when the test asks for it, and then whatever the onboarding flag, which UI
    /// tests never set.
    static func returnMayScan(uiTesting: Bool, uiTestOptIn: Bool, storeDegraded: Bool, onboarded: Bool) -> Bool {
        guard !storeDegraded else { return false }
        return uiTesting ? uiTestOptIn : onboarded
    }

    /// Refreshes discovery if `trigger` calls for it; returns once the scans it needed have ended.
    func request(_ trigger: Trigger) async {
        guard needsScan(trigger) else { return }
        if let worker {
            if trigger == .foregroundReturn {
                scansAgain = true
            }
            await worker.value
            return
        }
        let task = Task { await run() }
        worker = task
        await task.value
    }

    private func needsScan(_ trigger: Trigger) -> Bool {
        switch trigger {
        case .launch, .foregroundReturn:
            return true
        case .mapEntry:
            // A scan of a network the phone has left since is not a scan of this one.
            guard let last = discovery.lastScanDate, discovery.lastScanIsCurrent else { return true }
            return now().timeIntervalSince(last) >= Self.staleAfter
        }
    }

    private func run() async {
        repeat {
            scansAgain = false
            if discovery.isScanning {
                // Someone else's scan (the Map's button, a network change, a replacement). If it
                // runs to the end on this network it is the refresh; a dropped one is not.
                let before = discovery.lastScanDate
                await scanEnd()
                if discovery.lastScanDate != before, discovery.lastScanIsCurrent {
                    continue
                }
            }
            willScan()
            await discovery.scanNetwork(profile: network())
        } while scansAgain
        // Cleared in the same main-actor turn as the loop's last check, so no request joins a
        // worker that has stopped scanning.
        worker = nil
    }

    private func scanEnd() async {
        while discovery.isScanning {
            let waiter = ObservationChangeWaiter()
            await waiter.wait { onChange in
                withObservationTracking {
                    _ = discovery.isScanning
                } onChange: {
                    onChange()
                }
            }
        }
    }
}
