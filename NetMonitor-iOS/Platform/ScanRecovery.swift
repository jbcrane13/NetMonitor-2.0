import NetMonitorCore
import UIKit

/// The replacement for a scan dropped because its token went stale (#628), raised by both drop
/// points: `DeviceDiscoveryService` (a finished scan, a published one retracted before it was
/// saved, or a manual network's scan ended by a network change) and the UI-test discovery's
/// path-change seam.
///
/// Each network is owed its own replacement: the phone's network, and each manual network by ID.
/// One coalesced replacement per network once the path is quiet, in the foreground only, at most
/// `ReplacementScans.maxAttempts` per network until a scan of that network is reconciled
/// (`scanSaved(networks:date:)`: the replacement's own scan, or rows of that network) or, for the
/// phone's network, the automatic refresh scans it (`scanSuperseded()`). A scan dropped, or a
/// replacement due, while the app is not active spends no attempt and is scheduled once it is.
@MainActor
final class ScanRecovery {
    static let shared = ScanRecovery(
        generation: NetworkJoinClock.shared.generation, quietSleep: ScanRecovery.quietSleep,
        isActive: { UIApplication.shared.applicationState == .active }
    )

    private let generation: JoinGeneration
    private let quietSleep: @Sendable (Duration) async -> Void
    private let isActive: @MainActor () -> Bool
    /// Scans a network: the manual network a dropped scan scanned, or, with nil, the network the
    /// phone is on now. Set by the app at launch; it asks `admitReplacement(of:)` right before the
    /// scan starts.
    var rescan: (@MainActor (NetworkProfile?) -> Void)?
    /// The ID of the network the phone is on, to tell its saved scans from a manual network's.
    var phonesNetwork: @MainActor () -> UUID? = { nil }
    /// Set while a replacement is being started, for the UI-test discovery's path-change seam.
    private var startingReplacement = false
    /// The replacements owed, by network: nil is the phone's network, an ID a manual network.
    private var owed: [UUID?: ReplacementScans] = [:]
    /// The manual networks owed a replacement.
    private var manualNetworks: [UUID: NetworkProfile] = [:]
    /// Networks whose replacement could not start because the app was not in the foreground.
    private var unstarted: Set<UUID?> = []
    /// Networks whose replacement ran to the end and is not yet known to be saved, with that
    /// scan's date: what the saved-device updater names it by.
    private var completed: [UUID?: Date] = [:]
    /// The date of the latest scan reconciled. Scans are reconciled oldest first, so a finished
    /// scan no later than this has had its turn: reconciled, or passed over because the next scan
    /// was published before the updater saw it.
    private var lastSaved: Date?

    /// Replacements started or waiting, over every network.
    var attempts: Int {
        owed.values.reduce(0) { $0 + $1.attempts }
    }

    init(
        generation: JoinGeneration, quietSleep: @escaping @Sendable (Duration) async -> Void,
        isActive: @escaping @MainActor () -> Bool
    ) {
        self.generation = generation
        self.quietSleep = quietSleep
        self.isActive = isActive
    }

    /// The quiet-period wait. Under the UI-test path-change seam it is 30 s, so a test can see what a
    /// dropped scan left (nothing saved) before the replacement saves (DEBUG builds only).
    private static var quietSleep: @Sendable (Duration) async -> Void {
        #if DEBUG
        if UITestBootstrap.isUITesting, ProcessInfo.processInfo.environment["UITEST_SCAN_PATH_CHANGE"] == "1" {
            return { _ in try? await Task.sleep(for: .seconds(30)) }
        }
        #endif
        return { try? await Task.sleep(for: $0) }
    }

    /// Whether the scan now starting is a replacement; reading it clears it.
    func takeReplacementFlag() -> Bool {
        defer { startingReplacement = false }
        return startingReplacement
    }

    /// A scan of `profile` (nil: a subnet scan) was dropped: schedule its network's replacement,
    /// now when the app is active, otherwise once it is (`returnedToForeground()`). A manual
    /// network is scanned again; the local network is detected again.
    func scanDropped(_ profile: NetworkProfile?) {
        guard rescan != nil else { return }
        let manual = profile.flatMap { $0.isLocal && $0.discoveryMethod == .auto ? nil : $0 }
        if let manual {
            manualNetworks[manual.id] = manual
        }
        completed.removeValue(forKey: manual?.id)
        // Not active (in the background, or behind Control Center or a system alert): the network
        // is still owed its scan, and no attempt is spent until the app is active again.
        guard isActive() else {
            unstarted.insert(manual?.id)
            return
        }
        schedule(manual?.id)
    }

    /// Whether a replacement of `profile`'s network, whose turn has come, may start now: only in
    /// the foreground. One that may not gives its attempt back and stays owed.
    func admitReplacement(of profile: NetworkProfile?) -> Bool {
        let network = Self.key(profile)
        guard isActive() else {
            // Parked only while still owed: one discharged while the replacement waited its turn
            // (saved, or stood in for by the refresh) is not brought back.
            if let replacements = owed[network] {
                replacements.returnAttempt()
                unstarted.insert(network)
            }
            return false
        }
        startingReplacement = true
        return true
    }

    /// A replacement of `profile`'s network ran to the end. Its network is owed nothing more once
    /// that very scan is reconciled (`scanSaved`, by its date): a scan that found no devices names
    /// no network when it is saved. One dropped before it is saved stays counted (`scanDropped`).
    func replacementCompleted(of profile: NetworkProfile?, scan: FinishedScan) {
        let network = Self.key(profile)
        if let lastSaved, scan.date <= lastSaved {
            discharge(network)
        } else {
            completed[network] = scan.date
        }
    }

    /// The app is active again: a replacement that could not start while it was not is scheduled
    /// again. After a return from the background the return's own scan of the phone's network
    /// starts first and stands in for that network's (`scanSuperseded()`); after a spell of being
    /// only inactive (Control Center, a system alert) no such scan follows.
    func returnedToForeground() {
        let parked = unstarted
        unstarted = []
        for network in parked {
            schedule(network)
        }
    }

    /// The automatic refresh is starting a scan of the phone's network (#718): it stands in for
    /// that network's replacement. A manual network's replacement goes on waiting.
    func scanSuperseded() {
        discharge(nil)
    }

    /// The scan published at `date` was reconciled, with rows for `networks`: the replacements of
    /// those networks are no longer owed, nor is one whose own scan this was, or whose own scan
    /// is older (it was passed over, and will not be reconciled). The phone's network is among them
    /// when its ID is (`phonesNetwork`). An earlier scan's reconcile ends no finished replacement.
    func scanSaved(networks: Set<UUID>, date: Date? = nil) {
        if let date {
            lastSaved = max(date, lastSaved ?? date)
            for network in completed.filter({ $0.value <= date }).keys {
                discharge(network)
            }
        }
        // By its rows, unless that network's replacement has finished and awaits its own
        // reconcile: these rows are then an earlier scan's.
        for network in networks where (owed[network] != nil || unstarted.contains(network)) && awaitsNoOtherScan(network, date) {
            discharge(network)
        }
        if let home = phonesNetwork(), networks.contains(home), awaitsNoOtherScan(nil, date) {
            discharge(nil)
        }
    }

    private func awaitsNoOtherScan(_ network: UUID?, _ date: Date?) -> Bool {
        guard let awaited = completed[network] else { return true }
        return date.map { awaited <= $0 } ?? false
    }

    /// The network a scan of `profile` is counted under: nil for the phone's network.
    private static func key(_ profile: NetworkProfile?) -> UUID? {
        profile.flatMap { $0.isLocal && $0.discoveryMethod == .auto ? nil : $0.id }
    }

    private func schedule(_ network: UUID?) {
        let replacements = owed[network] ?? ReplacementScans(generation: generation, sleep: quietSleep)
        owed[network] = replacements
        replacements.scanDropped { [weak self] in
            guard let self else { return false }
            guard isActive(), let rescan else {
                unstarted.insert(network)
                return false
            }
            rescan(network.flatMap { self.manualNetworks[$0] })
            return true
        }
    }

    private func discharge(_ network: UUID?) {
        owed[network]?.reset()
        owed[network] = nil
        unstarted.remove(network)
        completed.removeValue(forKey: network)
        if let network {
            manualNetworks[network] = nil
        }
    }
}
