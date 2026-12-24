import Foundation
import NetMonitorCore

/// A scan asked for through `DiscoveryRefresh` that ran to the end.
struct Scanned {
    /// The network it scanned.
    let network: NetworkProfile?
    let finished: FinishedScan
}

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
        /// The phone joined another network.
        case networkChange
    }

    /// The age at which a completed scan no longer excuses a Map entry.
    static let staleAfter: TimeInterval = 5 * 60

    private let discovery: any DeviceDiscoveryServiceProtocol
    private let network: @MainActor () -> NetworkProfile?
    private let detectsSubnet: @MainActor () -> Bool
    private let now: () -> Date
    private let rescan: @MainActor (NetworkProfile?, _ scans: Bool) async -> Void
    /// Whether the app may start a scan by itself for a trigger (`automaticScanAllowed`). Entering
    /// the Map is the user's own move and is not asked about.
    var allowsAutomaticScan: @MainActor (Trigger) -> Bool = { _ in true }
    /// The scans being run for the requests made so far.
    private var worker: Task<Void, Never>?
    /// A return from the background arrived while `worker` was scanning.
    private var scansAgain = false
    /// Called once when `worker` ends, for the requests waiting their turn behind it.
    private var workerEnded: [@Sendable () -> Void] = []

    /// - Parameters:
    ///   - network: the network to scan; nil scans the subnet the phone detects.
    ///   - detectsSubnet: whether the phone's Wi-Fi has a subnet to scan when `network` has none.
    ///   - rescan: ends a scan of the network the phone left and drops its devices, then, if told
    ///     to, scans the one it joined.
    init(
        discovery: any DeviceDiscoveryServiceProtocol,
        network: @escaping @MainActor () -> NetworkProfile? = { CurrentNetwork.detected() },
        detectsSubnet: @escaping @MainActor () -> Bool = { true },
        now: @escaping () -> Date = Date.init,
        rescan: (@MainActor (NetworkProfile?, _ scans: Bool) async -> Void)? = nil
    ) {
        self.rescan = rescan ?? { if $1 { await discovery.scanNetwork(profile: $0) } }
        self.discovery = discovery
        self.network = network
        self.detectsSubnet = detectsSubnet
        self.now = now
    }

    /// Whether the app may start a scan by itself (launch, return, network change): never without a
    /// store, nor before onboarding has asked for local network access (the scan would raise that
    /// prompt first). Under a UI test only when the test asks for it, and then whatever the
    /// onboarding flag, which UI tests never set.
    static func automaticScanAllowed(uiTesting: Bool, uiTestOptIn: Bool, storeDegraded: Bool, onboarded: Bool) -> Bool {
        guard !storeDegraded else { return false }
        return uiTesting ? uiTestOptIn : onboarded
    }

    /// Refreshes discovery if `trigger` calls for it; returns once the scans it needed have ended.
    func request(_ trigger: Trigger) async {
        guard trigger == .mapEntry || allowsAutomaticScan(trigger), needsScan(trigger) else { return }
        if worker != nil {
            if trigger == .foregroundReturn {
                scansAgain = true
            }
        } else {
            worker = Task { await run() }
        }
        // Not the worker's value: a caller whose task is cancelled (the Map's `.task`, when the
        // view goes away) returns at once, and the scans go on for the others.
        await workerEnd()
    }

    /// The phone joined `profile`'s network: the old one's scan and devices go, and this one is
    /// scanned, unless automatic scans are not allowed yet or it is no local network (Wi-Fi was left
    /// for cellular).
    func networkChanged(to profile: NetworkProfile?) async {
        await rescan(profile, allowsAutomaticScan(.networkChange) && isOnLocalNetwork)
    }

    /// Scans a network someone asked for (the Map's button, a network picked or added), once no
    /// other scan runs: the service would ignore it during one, and that scan may be of another
    /// network, such as the launch scan while the Map restores a picked network.
    ///
    /// A request whose task is cancelled (its view went away) stops waiting and starts no scan.
    /// - Returns: whether the scan this request started ran to the end on the network the phone is
    ///   still on: not when it was stopped or dropped. A scan dropped ahead of it, while it waited,
    ///   does not count against it (#628).
    @discardableResult
    func scan(_ profile: NetworkProfile?) async -> Bool {
        await scanned(profile) != nil
    }

    /// As `scan(_:)`, with the scan itself and the network it scanned: what the caller records is
    /// this scan's, whatever was published since.
    func scanned(_ profile: NetworkProfile?) async -> Scanned? {
        await turn()
        guard !Task.isCancelled else { return nil }
        // No suspension since the check, so the service takes this scan.
        let target = admitted(profile)
        let outcome = await discovery.scan(profile: target)
        return outcome.finished.map { Scanned(network: target, finished: $0) }
    }

    /// The network to scan for a request that waited its turn. A manual network someone picked is
    /// scanned as asked. The phone's network is detected again now: the phone may have moved while
    /// the request waited, and the profile read before the wait would send the old network's
    /// addresses onto the new one. When none is detected (the network joined is not saved yet) the
    /// scan is of whatever subnet the phone is on, never of the profile read before the wait.
    private func admitted(_ profile: NetworkProfile?) -> NetworkProfile? {
        if let profile, !(profile.isLocal && profile.discoveryMethod == .auto) {
            return profile
        }
        return network()
    }

    /// Whether `scan` still stands (`scanIsCurrent`): ask right before recording anything of it.
    func isCurrent(_ scan: FinishedScan) -> Bool {
        discovery.scanIsCurrent(scan)
    }

    /// Runs the replacement scans `recovery` asks for (#628): of the manual network the dropped scan
    /// scanned, or with nil the network the phone is on now. Each waits its turn as any scan asked
    /// for does: a return's scan may be running, during which the service would ignore it (#718).
    func runReplacements(for recovery: ScanRecovery) {
        recovery.rescan = { [self, isActive = recovery.isActive] profile in
            guard profile != nil || isOnLocalNetwork else { return false }
            Task { await runReplacement(of: profile, isActive: isActive) }
            return true
        }
    }

    /// The replacement of a dropped scan of `profile`: none when, its turn come, the app has left the
    /// foreground, nor of the phone's network when the phone is on no local one.
    func runReplacement(of profile: NetworkProfile?, isActive: @MainActor () -> Bool) async {
        await turn()
        guard isActive(), profile != nil || isOnLocalNetwork else { return }
        await scan(profile)
    }

    /// Whether the last scan that ran to the end was of the network the phone is on and is still
    /// current: a scan of a manual or companion network stays current too, but is no refresh of
    /// this one. A scan with no network named was of the subnet the phone detected: it stands for the
    /// phone's network only while none is named still, since the Map lists none of its devices under
    /// a network saved afterwards.
    private var lastScanIsOfThePhonesNetwork: Bool {
        guard discovery.lastScanIsCurrent else { return false }
        guard let scanned = discovery.completedScanToken?.networkID else { return network() == nil }
        return scanned == network()?.id
    }

    /// Returns once no scan runs and none is owed to an earlier request, or at once when the
    /// waiting task is cancelled.
    private func turn() async {
        while !Task.isCancelled, worker != nil || discovery.isScanning {
            if worker != nil {
                await workerEnd()
            } else {
                await scanEnd()
            }
        }
    }

    /// Returns once the worker has ended, or at once when the waiting task is cancelled. The worker
    /// is not awaited by its value: that would hold a cancelled caller until every scan of the
    /// worker's has ended.
    private func workerEnd() async {
        guard worker != nil else { return }
        let waiter = ObservationChangeWaiter()
        await waiter.wait { workerEnded.append($0) }
    }

    private func needsScan(_ trigger: Trigger) -> Bool {
        switch trigger {
        case .launch, .foregroundReturn, .networkChange:
            return true
        case .mapEntry:
            // A scan of a network the phone has left since, or of another network picked for the
            // Map, is not a scan of this one.
            guard let last = discovery.lastScanDate, lastScanIsOfThePhonesNetwork else { return true }
            return now().timeIntervalSince(last) >= Self.staleAfter
        }
    }

    /// Whether the phone is on a local network. Without one the service would scan a guessed subnet,
    /// find nothing, and publish that as the latest scan, to the widget too. The cellular interface
    /// is saved as the local network when it is the only one, and is not one to scan.
    private var isOnLocalNetwork: Bool {
        guard let network = network() else { return detectsSubnet() }
        // A VPN's interface is typed as wired and ranks above cellular, so without Wi-Fi it is the one saved.
        let isTunnel = ["utun", "ipsec", "ppp"].contains { network.interfaceName.hasPrefix($0) }
        return network.connectionType != .cellular && !isTunnel
    }

    private func run() async {
        repeat {
            scansAgain = false
            if discovery.isScanning {
                // Someone else's scan (the Map's button, a network change, a replacement). If it
                // runs to the end on this network it is the refresh; a dropped one is not.
                let before = discovery.lastScanDate
                await scanEnd()
                if discovery.lastScanDate != before, lastScanIsOfThePhonesNetwork {
                    continue
                }
            }
            // A return that arrived while this waited is covered by the scan starting now; one
            // that arrives during it still gets one more.
            scansAgain = false
            guard isOnLocalNetwork else { break }
            await discovery.scanNetwork(profile: network())
        } while scansAgain
        // Cleared in the same main-actor turn as the loop's last check, so no request joins a
        // worker that has stopped scanning.
        worker = nil
        let waiting = workerEnded
        workerEnded = []
        waiting.forEach { $0() }
    }

    /// Returns once no scan runs, or at once when the waiting task is cancelled: the waiter resumes
    /// a cancelled caller without waiting, so looping on would spin on the main actor.
    private func scanEnd() async {
        while discovery.isScanning, !Task.isCancelled {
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

// MARK: - UI tests

extension UITestBootstrap {
    /// With `UITEST_LAUNCH_SCAN=1` and `UITEST_FAKE_DEVICES=1`: a cold launch scans, as it does
    /// outside UI tests (#718), against the UI-test discovery. Always false in release builds.
    static var scansAtLaunch: Bool {
        #if DEBUG
        UITestFakeDeviceFeed.isEnabled && ProcessInfo.processInfo.environment["UITEST_LAUNCH_SCAN"] == "1"
        #else
        false
        #endif
    }

    /// `UITEST_SCAN_AGE=<seconds>`: how much older than it is the last scan reads to the Map's
    /// stale-entry rule, so a test needn't wait five minutes. Always 0 in release builds.
    static var addedScanAge: TimeInterval {
        #if DEBUG
        isUITesting ? ProcessInfo.processInfo.environment["UITEST_SCAN_AGE"].flatMap(TimeInterval.init) ?? 0 : 0
        #else
        0
        #endif
    }

    /// With `UITEST_RETURN_SCAN=1` and `UITEST_FAKE_DEVICES=1`: a return from the background scans
    /// again, as it does outside UI tests (#718), against the UI-test discovery. Always false in
    /// release builds.
    static var scansOnForegroundReturn: Bool {
        #if DEBUG
        UITestFakeDeviceFeed.isEnabled && ProcessInfo.processInfo.environment["UITEST_RETURN_SCAN"] == "1"
        #else
        false
        #endif
    }
}
