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
/// (`scanSaved(networks:)`) or, for the phone's network, the automatic refresh scans it
/// (`scanSuperseded()`). A replacement the app couldn't start (it left the foreground) isn't spent,
/// and a manual network's is scheduled again on the return.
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
    /// Networks whose replacement ran to the end and is not yet known to be saved.
    private var completed: Set<UUID?> = []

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

    /// A scan of `profile` (nil: a subnet scan) was dropped: schedule its network's replacement
    /// while the app is in the foreground. A manual network is scanned again; the local network is
    /// detected again.
    func scanDropped(_ profile: NetworkProfile?) {
        guard isActive(), rescan != nil else { return }
        let manual = profile.flatMap { $0.isLocal && $0.discoveryMethod == .auto ? nil : $0 }
        if let manual {
            manualNetworks[manual.id] = manual
        }
        completed.remove(manual?.id)
        schedule(manual?.id)
    }

    /// Whether a replacement of `profile`'s network, whose turn has come, may start now: only in
    /// the foreground. One that may not gives its attempt back and stays owed.
    func admitReplacement(of profile: NetworkProfile?) -> Bool {
        let network = Self.key(profile)
        guard isActive() else {
            owed[network]?.returnAttempt()
            unstarted.insert(network)
            return false
        }
        startingReplacement = true
        return true
    }

    /// A replacement of `profile`'s network ran to the end. Its network is owed nothing more once
    /// a scan is next reconciled: a scan that found no devices names no network when it is saved.
    /// One dropped before it is saved stays counted (`scanDropped`).
    func replacementCompleted(of profile: NetworkProfile?, scan: FinishedScan) {
        completed.insert(Self.key(profile))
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

    /// A scan's rows were reconciled, for `networks`: the replacements of those networks are no
    /// longer owed. The phone's network is among them when its ID is (`phonesNetwork`).
    func scanSaved(networks: Set<UUID>, date: Date? = nil) {
        for network in completed {
            discharge(network)
        }
        for network in networks where owed[network] != nil || unstarted.contains(network) {
            discharge(network)
        }
        if let home = phonesNetwork(), networks.contains(home) {
            discharge(nil)
        }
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
        completed.remove(network)
        if let network {
            manualNetworks[network] = nil
        }
    }
}
