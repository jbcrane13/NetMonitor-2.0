// swiftlint:disable type_body_length
import Foundation
import SwiftData
import NetMonitorCore
import NetworkScanKit
import Network
import Darwin
import os

@MainActor
@Observable
final class DeviceDiscoveryCoordinator {

    private(set) var isScanning: Bool = false
    /// The scanned network's saved rows, every interface its own row: what matching and
    /// reconciling read. Views read ``projectedDevices``.
    private(set) var discoveredDevices: [LocalDevice] = []
    /// The network's devices as every view shows them (#594): `discoveredDevices` (all the
    /// network's rows, so groups are complete) projected, one entry per device, latest first. A row
    /// deleted since the last load (Remove this interface) is left out.
    var projectedDevices: [DeviceProjection] { DeviceGroups.project(discoveredDevices.filter { $0.modelContext != nil && !$0.isDeleted }) }
    private(set) var lastScanTime: Date?
    private(set) var scanProgress: Double = 0.0
    private(set) var networkProfile: NetworkProfile?
    /// Receives what a completed scan changed, one event per device at most (#603): joined, came
    /// online, went offline (under the grace policy), changed. Also gets the scanned network's ID.
    /// The events are Core's `DeviceEventDispatcher` batches, which only the reconcile that applied
    /// the scan delivers.
    typealias DeviceChangeHandler = @MainActor (_ changes: [DeviceChangeEvent], _ profileID: UUID?) -> Void
    /// Every subscriber gets each change: the alert dispatcher and the event recorder (#491).
    private(set) var deviceChangeHandlers: [DeviceChangeHandler] = []
    /// Receives each completed scan's network and how many devices it found (#491); not called for
    /// a scan in which nothing answered or whose rows couldn't be saved (#596).
    typealias ScanCompletedHandler = @MainActor (_ profileID: UUID?, _ deviceCount: Int) -> Void
    private(set) var scanCompletedHandlers: [ScanCompletedHandler] = []
    /// Where the reconciler delivers each applied scan's device events (#603); `.shared` in the
    /// app, a fresh one per test.
    private let dispatcher: any DeviceEventDispatcherProtocol
    /// This coordinator's subscription to `dispatcher`, ended when it goes.
    private var dispatcherSubscription: UUID?
    /// Batches delivered while a reconcile runs, handed to the handlers once the rows are
    /// reloaded, so a handler reading `discoveredDevices` finds a device that just joined.
    private var heldBatches: [DeviceEventBatch]?
    /// Asks the on-device model what this network's devices are after each completed scan
    /// (#449). Nil, the default, turns suggestions off: only the app passes one, so tests
    /// never reach the real model.
    let suggester: DeviceSuggester?
    /// Whether the last scan the user asked for was refused for want of a local network (#926).
    /// The scan controls say so until a scan starts.
    private(set) var scanLackedNetwork = false
    private(set) var refusedTarget: NetworkProfile?
    /// The suggestion pass started by the last completed scan. Cancelled when a scan starts or
    /// stops and before rows are deleted, so it never writes to a deleted row.
    private(set) var suggestionTask: Task<Void, Never>?
    /// Bumped when suggestions change. The suggester keeps a suggested type in UserDefaults,
    /// which SwiftUI doesn't observe, so views read this to redraw.
    private(set) var suggestionRevision = 0

    let modelContext: ModelContext
    let bonjourScanner: BonjourDiscoveryService
    private let nameResolver: ShellDeviceNameResolver
    private let macVendorService: MACVendorLookupService
    let networkProfileManager: NetworkProfileManager
    private let localInterfaces: () -> [NetworkUtilities.InterfaceIPv4]

    /// Builds the `ScanEngine` pipeline for a scan from every dependency a phase might need
    /// (E9). Defaulted to the production `ScanPipeline.standard` (real ARP/Bonjour discovery
    /// plus the macOS enrichment step) so existing construction sites compile untouched;
    /// tests inject a fixture pipeline for deterministic runs.
    private let pipelineFactory: @Sendable (ScanPipelineInputs) -> ScanPipeline

    /// Probes `host:port` for the `QuickPortScanPhase`: the real raw-socket `PortProbe.probe`, or the
    /// yes/no `portChecker` tests inject, read through `PortProbe.from` (no is refused).
    private let portProber: @Sendable (_ host: String, _ port: Int, _ timeoutMs: Int32) async -> PortProbe

    /// Pings a host and returns the measured latency, or `nil` if unreachable. Defaulted to
    /// the real shell `/sbin/ping` (3 probes, min latency); tests inject a stub. The
    /// `ShellPingLatencyPhase`'s dependency (ADR-003 fallback, E3).
    private let pingRunner: @Sendable (_ host: String) async -> Double?
    private let reviewPrompt: ReviewPromptPolicy?
    /// Each network's reconciled scans, which the grace policy counts misses against (#596).
    private let scanHistory: ScanHistory
    /// When a missed device goes offline: shared with the iPhone.
    private let gracePolicy: DeviceGracePolicy
    /// When a scan happens; read once per scan. UI tests step it to pass the grace interval.
    private let clock: @MainActor () -> Date
    /// The time presence is shown as of (#583); UI tests move it ahead to show a stale network.
    private let presenceClock: @MainActor () -> Date
    /// The latest time `clock` gave. Presence is shown as of it when it is ahead of
    /// `presenceClock`, as under the UI tests' stepped scan clock.
    private var lastScanClockReading: Date?
    /// Bumped once a scan is recorded in `scanHistory`, which isn't observable, so views reading
    /// `presence()` update.
    private var presenceRevision = 0
    /// How the reconciler and the identification probe (#649) read the rows; tests make it fail.
    let reconcilerFetch: @MainActor (ModelContext) throws -> [LocalDevice]

    private(set) var scanTask: Task<Void, Never>?
    /// The Bonjour browse the latest scan started: scans stop only their own (#842).
    private var scanBrowse: UInt64?
    /// The latest scan's run: only its end resets the scan state (#847).
    private var scanRun = 0

    /// Set once per scan the first time the engine reports progress from one of the four
    /// enrichment phases — gates the single sparse merge at the discovery→enrichment
    /// transition (E2) so progressive display fires exactly once per scan.
    private var didMergeAtEnrichmentTransition = false

    /// Latencies the running scan measured at the discovery→enrichment transition, by row ID (#628):
    /// shown through `presence()` and saved only by the final reconcile, so a scan dropped because
    /// the path changed leaves no row write. Cleared when the scan ends.
    private(set) var progressiveLatency: [UUID: Double] = [:]

    /// The replacement for a scan dropped because the path changed while it ran (#628).
    let replacementScans: ReplacementScans
    /// Where device observations' tokens come from (#628); detail probes take theirs here too.
    let joinClock: NetworkJoinClock
    /// Which same-subnet network the Mac is on (#628 PR B); nil leaves identification off. A network
    /// identified after a hold is scanned once, after the detection that settled it returns.
    var identity: NetworkIdentityController? {
        didSet { wireIdentity() }
    }

    /// The identification probe is running: it shares the Bonjour browser, so no scan starts meanwhile.
    var isProbing = false
    /// The latest identification probe's run: only it ends the run (`isProbing`).
    var probeRun = 0
    /// A manual network's scan asked for while the probe ran: it runs, for that network, when the probe ends (#645).
    var queuedManual: NetworkProfile?
    /// The local network's scan asked for while identifying: it runs, under the identified ID, once settled.
    var localScanQueued = false
    /// The routed IPv4 gateway, for the identification probe's site anchor.
    let gatewayIP: @MainActor () -> String?

    /// Matches iOS `DeviceDiscoveryService.maxHostsPerScan` — a bound on how many
    /// addresses `hostAddresses(limit:)` enumerates for very large subnets.
    private static let maxHostsPerScan = 1024

    /// The phase IDs of the four macOS enrichment phases (E9's `standardEnrichmentStep`).
    /// The engine reports progress from these once they start, which is the
    /// discovery→enrichment transition the sparse merge (E2) fires on.
    private static let enrichmentPhaseIDs: Set<ScanPhaseID> = [
        .shellNameResolution, .vendorLookup, .portScan, .shellPingLatency,
    ]

    init(
        modelContext: ModelContext,
        bonjourScanner: BonjourDiscoveryService,
        nameResolver: ShellDeviceNameResolver = ShellDeviceNameResolver(),
        macVendorService: MACVendorLookupService = MACVendorLookupService(),
        networkProfileManager: NetworkProfileManager,
        localInterfaces: @escaping () -> [NetworkUtilities.InterfaceIPv4] = NetworkUtilities.upInterfaceIPv4s,
        pipelineFactory: @escaping @Sendable (ScanPipelineInputs) -> ScanPipeline = { inputs in
            ScanPipeline.standard(
                bonjourServiceProvider: inputs.bonjourServiceProvider,
                bonjourStopProvider: inputs.bonjourStopProvider,
                // macOS keeps the shell ping's min-of-3 semantics (E3): 3 ICMP echoes per
                // host instead of iOS's default 1.
                latencyPhase: ICMPLatencyPhase(probeCount: 3),
                // Through the gateway's DNS too: a VPN's DNS (Tailscale) knows no LAN names.
                nameResolver: { await GatewayNameResolver().resolve(ipAddress: $0) },
                // The enrolled UniFi controller's list, then the Mac's own enrichment.
                trailingSteps: [ScanPipeline.Step(phases: [UniFiInventoryPhase()], concurrent: false), inputs.standardEnrichmentStep]
            )
        },
        portChecker: (@Sendable (_ host: String, _ port: Int, _ timeoutMs: Int32) async -> Bool)? = nil,
        pingRunner: @escaping @Sendable (_ host: String) async -> Double? = DeviceDiscoveryCoordinator.shellPing,
        reviewPrompt: ReviewPromptPolicy? = nil,
        suggester: DeviceSuggester? = nil,
        scanHistory: ScanHistory = ScanHistory(),
        gracePolicy: DeviceGracePolicy = DeviceGracePolicy(),
        clock: @escaping @MainActor () -> Date = Date.init,
        presenceClock: @escaping @MainActor () -> Date = Date.init,
        reconcilerFetch: @escaping @MainActor (ModelContext) throws -> [LocalDevice] = ScanReconciler.fetchAllRows,
        dispatcher: any DeviceEventDispatcherProtocol,
        joinClock: NetworkJoinClock = .shared,
        gatewayIP: @escaping @MainActor () -> String? = { NetworkUtilities.detectRoutedGateway() }
    ) {
        self.joinClock = joinClock
        self.gatewayIP = gatewayIP
        replacementScans = ReplacementScans(generation: joinClock.generation)
        self.modelContext = modelContext
        self.bonjourScanner = bonjourScanner
        self.nameResolver = nameResolver
        self.macVendorService = macVendorService
        self.networkProfileManager = networkProfileManager
        self.localInterfaces = localInterfaces
        self.pipelineFactory = pipelineFactory
        portProber = portChecker.map(PortProbe.from) ?? PortProbe.probe
        self.pingRunner = pingRunner
        self.reviewPrompt = reviewPrompt
        self.suggester = suggester
        self.scanHistory = scanHistory
        self.gracePolicy = gracePolicy
        self.clock = clock
        self.presenceClock = presenceClock
        self.reconcilerFetch = reconcilerFetch
        self.dispatcher = dispatcher
        self.networkProfile = networkProfileManager.activeProfile
        loadPersistedDevices(for: effectiveProfileID())
        // The one subscription (#603): every batch goes to this coordinator's handlers.
        dispatcherSubscription = dispatcher.subscribe(owner: self) { [weak self] batch in
            self?.received(batch)
        }
    }

    var selectedInterface: String? {
        networkProfile?.interfaceName
    }

    /// - Parameter countsTowardReviewPrompt: `false` for scans the user didn't start here
    ///   (launch scan, companion requests), so they don't trigger the review prompt (#337).
    @discardableResult
    func startScan(countsTowardReviewPrompt: Bool = true) -> Bool { // swiftlint:disable:this cyclomatic_complexity
        guard !isScanning, !isProbing, let context = makeScanContext() else { return false }
        cancelSuggestions()
        scanRun += 1
        let run = scanRun
        (scanLackedNetwork, refusedTarget) = (false, nil)
        isScanning = true
        scanProgress = 0.0
        didMergeAtEnrichmentTransition = false

        let profileID = effectiveProfileID()
        // The scan's one time: the sparse merge and the reconcile share it.
        let scanTime = readClock()
        // The join it runs under: it establishes the network for Ask's pings only if none happens
        // while it runs (#579).
        // The path the scan's observations start on (#628): checked right before they're saved, and
        // a scan saved under it establishes the network for Ask's pings (#579). Its network is named
        // only for the local network, checked against where the Mac is at commit.
        let token = joinClock.token(for: networkProfileManager.localProfile?.id == profileID ? profileID : nil)
        loadPersistedDevices(for: profileID)

        let bonjourScannerRef = bonjourScanner

        scanTask = Task {
            defer {
                if run == scanRun {
                    isScanning = false
                    progressiveLatency = [:]
                }
                Task { @MainActor [weak self] in self?.runQueuedScanIfFree() }
            }
            do {
                try Task.checkCancellation()

                bonjourScannerRef.startDiscovery()
                let browse = bonjourScannerRef.generation
                scanBrowse = browse
                defer { bonjourScannerRef.stopDiscovery(generation: browse) }
                // The scan's Bonjour wait counts from when the browsers are up (#886).
                await bonjourScannerRef.browsersStarted()
                try Task.checkCancellation()
                guard bonjourScannerRef.generation == browse else { return }
                // The network changed meanwhile: drop the scan now, so its replacement runs.
                guard isCurrent(token) else {
                    _ = commitScan([], profileID: profileID, now: scanTime, token: token)
                    return
                }
                let pipeline = makePipeline(stopping: browse)

                let engine = ScanEngine()
                let accumulatorRef = engine.accumulator
                let enrichmentPhaseIDs = Self.enrichmentPhaseIDs
                let engineDevices = await engine.scan(pipeline: pipeline, context: context) { [weak self] progress, phaseID in
                    guard let self else { return }
                    await self.handleScanProgress(
                        progress,
                        phaseID: phaseID,
                        profileID: profileID,
                        accumulator: accumulatorRef,
                        enrichmentPhaseIDs: enrichmentPhaseIDs
                    )
                }

                // Partial results on cancellation must not drive a final merge / offline
                // pass — that would flip devices this scan simply didn't get to yet.
                try Task.checkCancellation()

                let allDiscovered = Self.mapDiscoveredDevices(engineDevices)
                // Rows and the Timeline move together: the reconcile that applies the scan delivers
                // its events (#603); a scan it skipped (nothing answered) or couldn't save writes none.
                let commit = commitScan(engineDevices, profileID: profileID, now: scanTime, token: token)
                // While identification holds the local network, no scan establishes it for Ask (#645).
                if commit == .applied, identity?.heldNetworkIDs.isEmpty != false {
                    joinClock.scanReconciled(token, at: scanTime, networkIsCurrent: networkProfileManager.observationNetworkIsCurrent)
                }
                Logger.discovery.notice("Scan finished: \(allDiscovered.count, privacy: .public) devices")
                scanProgress = 1.0
                // A dropped scan leaves no trace: no last scan time, no count, no review prompt (#628).
                guard commit != .dropped, commit != .held else { return }
                lastScanTime = Date()
                if commit == .applied {
                    for handler in scanCompletedHandlers {
                        handler(profileID, allDiscovered.count)
                    }
                }

                if let profileID {
                    updateProfileScanInfo(profileID: profileID, discovered: allDiscovered)
                }

                if countsTowardReviewPrompt {
                    reviewPrompt?.recordScanCompleted()
                }
                startSuggestions(profileID: profileID)
            } catch is CancellationError {
            } catch {
                Logger.discovery.error("Scan error: \(error, privacy: .public)")
            }
        }
        return true
    }

    /// Saves the scan's time, device count and whether the gateway answered on its profile.
    private func updateProfileScanInfo(profileID: UUID, discovered: [LocalDiscoveredDevice]) {
        let gatewayIP = networkProfile?.gatewayIP
            ?? networkProfileManager.profiles.first(where: { $0.id == profileID })?.gatewayIP
        let gatewayReachable = gatewayIP.map { gateway in
            discovered.contains(where: { $0.ipAddress == gateway })
        }
        networkProfileManager.updateProfileScanInfo(
            id: profileID,
            lastScanned: Date(),
            deviceCount: projectedDevices.count,
            gatewayReachable: gatewayReachable
        )
    }

    /// Handles one `ScanEngine` progress callback: updates `scanProgress` (E10 — the engine
    /// now drives the whole 0...1 bar, no `* 0.8` scaling) and, the first time a phase from
    /// the enrichment step reports progress, performs the sparse merge (E2) that keeps
    /// progressive display working now that macOS enrichment runs inside the engine instead
    /// of as post-scan `@MainActor` passes.
    ///
    /// The guard-and-set on `didMergeAtEnrichmentTransition` happens before any `await`, so
    /// concurrent calls from the four enrichment phases (which all start together) cannot
    /// race past it: this method is `@MainActor`-isolated, so calls are serialized, and the
    /// synchronous prefix of the first call to arrive completes before any other call's
    /// synchronous prefix can run.
    private func handleScanProgress(
        _ progress: Double,
        phaseID: ScanPhaseID,
        profileID: UUID?,
        accumulator: ScanAccumulator,
        enrichmentPhaseIDs: Set<ScanPhaseID>
    ) async {
        // `stopScan()` cancels `scanTask`, but the engine may already be inside this callback.
        // Never touch SwiftData after cancellation: the owner may be tearing down, and a
        // fetch against a released container traps inside SwiftData (#309).
        guard !Task.isCancelled else { return }
        scanProgress = min(progress, 1.0)

        guard !didMergeAtEnrichmentTransition, enrichmentPhaseIDs.contains(phaseID) else { return }
        didMergeAtEnrichmentTransition = true

        let snapshot = await accumulator.sortedSnapshot()
        guard !Task.isCancelled else { return }
        mergeSparseSnapshot(Self.mapDiscoveredDevices(snapshot), profileID: profileID)
    }

    /// The one entry point for every scan trigger (#484): `ScanPolicy` picks the network and
    /// whether to start, replace or ignore. Returns true when a scan was started.
    /// The launch scan fills the dashboard without waiting for Scan (#358).
    @discardableResult
    func rescan(_ reason: ScanReason) -> Bool {
        // A scan the user asked for starts a new replacement chain (#628).
        if case .user(let asked) = reason, !lacksNetwork(for: asked) {
            replacementScans.reset()
        }
        // Identification first (#645): a scan now would save nothing, and one runs once it's done.
        if queueWhileIdentifying(reason) {
            return false
        }
        let decision = ScanPolicy.decide(
            reason,
            isScanning: isScanning,
            local: networkProfileManager.connectedLocalProfile,
            current: networkProfile
        )
        let counts = reason.countsTowardReviewPrompt
        let name = reason.logLabel
        // Refused before anything changes (#926): only a scan the user asked for says so.
        if case .start(let profile) = decision, lacksNetwork(for: profile) {
            Logger.discovery.notice("Scan skipped (\(name, privacy: .public)): not connected to a local network")
            if case .user = reason { (scanLackedNetwork, refusedTarget) = (true, profile) }
            return false
        }
        switch decision {
        case .replace(let profile) where lacksNetwork(for: profile):
            // Refused before the running scan is stopped (#926).
            Logger.discovery.notice("Scan skipped (\(name, privacy: .public)): not connected to a local network")
            return false
        case .ignore:
            let why = isScanning ? "a scan is already running" : "not connected to a local network"
            Logger.discovery.notice("Scan skipped (\(name, privacy: .public)): \(why, privacy: .public)")
            return false
        case .start(let profile):
            if profile == nil, !startScan(countsTowardReviewPrompt: counts) {
                Logger.discovery.notice("Scan skipped (\(name, privacy: .public)): not connected to a local network")
                return false
            }
            noteScanStarting(profile)
            Logger.discovery.notice("Scan started (\(name, privacy: .public))")
            if let profile {
                scanNetwork(profile, countsTowardReviewPrompt: counts)
            }
        case .replace(let profile):
            // A scan of the old network would only probe addresses that aren't there any more (#359).
            noteScanStarting(profile)
            Logger.discovery.notice("Scan replaced (\(name, privacy: .public))")
            stopScan()
            scanNetwork(profile, countsTowardReviewPrompt: counts)
        }
        return true
    }

    /// The notice goes when a local network is back (#926). No scan starts by itself on the same one:
    /// the network-change monitor reports only a different network.
    func recheckLackedNetwork() {
        if !lacksNetwork(for: refusedTarget) { scanLackedNetwork = false }
    }

    /// Whether a scan of `profile` (nil: the current network) has nothing to run on (#914, #926): the
    /// network was detected automatically, there is no local network, and its own interface isn't up
    /// (a VPN's is, #915).
    private func lacksNetwork(for profile: NetworkProfile?) -> Bool {
        let target = profile ?? networkProfile
        let up = localInterfaces().filter { !$0.address.hasPrefix("169.254.") }
        return (target?.discoveryMethod ?? .auto) == .auto && !NetworkUtilities.hasLocalNetwork(up)
            && !up.contains { $0.name == target?.interfaceName }
    }

    func scanNetwork(_ profile: NetworkProfile, countsTowardReviewPrompt: Bool = true) {
        // A running scan keeps its network; switching state here would mislabel it (#353).
        guard !isScanning else { return }
        networkProfile = profile
        _ = networkProfileManager.switchProfile(id: profile.id)
        loadPersistedDevices(for: profile.id)
        startScan(countsTowardReviewPrompt: countsTowardReviewPrompt)
    }

    func stopScan() {
        progressiveLatency = [:]
        cancelSuggestions()
        scanTask?.cancel()
        scanTask = nil
        if let scanBrowse {
            bonjourScanner.stopDiscovery(generation: scanBrowse)
        }
        isScanning = false
    }

    // MARK: - Model suggestions (#449)

    /// Starts a suggestion pass over the network's rows. Not awaited by the scan.
    func startSuggestions(profileID: UUID?) {
        guard let suggester else { return }
        cancelSuggestions()
        let devices = fetchDevices(for: profileID)
        suggestionTask = Task {
            await suggester.suggest(for: devices)
            guard !Task.isCancelled else { return }
            saveSuggestions()
        }
    }

    /// Stops the suggestion pass. Call before deleting device rows.
    func cancelSuggestions() {
        suggestionTask?.cancel()
    }

    func isShowingSuggestion(_ device: LocalDevice) -> Bool {
        _ = suggestionRevision
        return suggester?.isShowingSuggestion(device) ?? false
    }

    func suggestedType(for device: LocalDevice) -> DeviceType? {
        _ = suggestionRevision
        return suggester?.suggestedType(for: device)
    }

    func acceptSuggestion(for device: LocalDevice) {
        guard modelContext.canChange(device) else { return }
        suggester?.accept(device)
        saveSuggestions()
    }

    func dismissSuggestion(for device: LocalDevice) {
        // A suggested type is kept outside the store: dismissing it changes no row (#1013).
        guard device.identity.withoutSuggestions == device.identity || modelContext.canChange(device) else { return }
        suggester?.dismiss(device)
        saveSuggestions()
    }

    private func saveSuggestions() {
        do { try modelContext.save() } catch {
            Logger.discovery.error("Failed to save suggestions: \(error, privacy: .public)")
        }
        suggestionRevision += 1
    }

    /// The progressive display at the discovery→enrichment transition (E2), before names are
    /// resolved: a fresh latency on the saved row with the device's own real MAC, nothing else
    /// (#596). It makes no rows: new devices appear at the final pass, seconds later, which on
    /// macOS 27 (no MACs) was already the case. Before names are known, a row made or claimed here
    /// could duplicate a saved device (a cached ARP alias, a MAC read before the hostname that
    /// would match a row without one, a row saved without a network) and strand its notes.
    /// Status and `lastSeen` are left to the final pass, so a cancelled or failed scan never leaves
    /// an old row reading Online. Cached sightings change nothing.
    ///
    /// The latency is kept in memory (`progressiveLatency`, shown through `presence()`), never
    /// written to the row (#628): the final reconcile saves it, and a scan dropped because the
    /// path changed leaves nothing.
    func mergeSparseSnapshot(_ devices: [LocalDiscoveredDevice], profileID: UUID?) {
        let rowsByMAC = Dictionary(grouping: fetchDevices(for: profileID)) { DeviceMatcher.normalizedMAC($0.macAddress) ?? "" }
        var measured = Set<String>()
        var latencies: [UUID: Double] = [:]
        for device in devices where !device.isCached {
            // One sighting per MAC: the first that answered.
            guard let mac = DeviceMatcher.normalizedMAC(device.macAddress), measured.insert(mac).inserted,
                  let latency = device.latency, let rows = rowsByMAC[mac], rows.count == 1
            else { continue }
            latencies[rows[0].id] = latency
        }
        progressiveLatency = latencies
        loadPersistedDevices(for: profileID)
    }

    /// Whether an observation that started with `token` may still be saved (#628): no path update,
    /// resume or join since, and its network still where the Mac is, by this coordinator's manager.
    func isCurrent(_ token: JoinToken) -> Bool {
        joinClock.isCurrent(token, networkIsCurrent: networkProfileManager.observationNetworkIsCurrent)
    }

    /// What became of a finished scan (#628).
    enum ScanCommit: Equatable {
        case applied
        /// Nothing answered, or the rows couldn't be saved.
        case notApplied
        /// A path update or resume invalidated the scan's token: nothing was saved, and one
        /// replacement scan is scheduled (`ReplacementScans`).
        case dropped
        /// Which same-subnet network the Mac is on isn't settled (#628 PR B): nothing was saved.
        case held
    }

    /// Saves a finished scan only if no path update or resume happened since it started (#628):
    /// the token check and the reconcile run in one main-actor block, with no `await` between.
    /// A dropped scan writes no row and schedules a replacement; an applied one starts a new chain.
    func commitScan(_ scan: [DiscoveredDevice], profileID: UUID?, now: Date, token: JoinToken) -> ScanCommit {
        guard isCurrent(token) else {
            Logger.discovery.notice("Scan dropped: the network path changed while it ran")
            // A manual network is scanned again; the local network is re-read when it starts.
            let manual = networkProfile.flatMap { $0.id == profileID && $0.discoveryMethod != .auto ? $0 : nil }
            replacementScans.scanDropped { [weak self] in
                self?.rescan(.replacement(manual: manual)) ?? false
            }
            return .dropped
        }
        // Which same-subnet network this is must be settled, and its router unchanged (#628 PR B).
        if identityHolds(profileID) {
            Logger.discovery.notice("Scan not saved: which network this is isn't settled")
            return .held
        }
        guard reconcileScan(scan, profileID: profileID, now: now) else { return .notApplied }
        replacementScans.reset()
        return .applied
    }

    /// The final merge of a completed scan (#596): `ScanReconciler`, shared with the iPhone, keeps
    /// the network's rows current (which row, online, cached, offline under `DeviceGracePolicy`),
    /// in its own context on the shared container, and infers types for the rows that answered.
    /// Then the Mac's own steps: one sparkline point per answering row, and for rows that didn't
    /// answer a maker or model from saved names (#439) and a type if still unknown. True when the scan was applied; false when it was
    /// skipped (nothing answered) or its rows couldn't be saved (logged; the next scan retries).
    /// When the network's latest scan was reconciled, on the clock that stamps `lastSeen`: the
    /// scan "as of" which Ask states presence (#452).
    func lastScanTime(for profileID: UUID?) -> Date? {
        scanHistory.lastScanTime(for: profileID)
    }

    @discardableResult
    func reconcileScan(_ scan: [DiscoveredDevice], profileID: UUID?, now: Date? = nil) -> Bool {
        let now = now ?? readClock()
        // The reconciler reads the store, so rows still unsaved here must reach it first.
        saveContext("devices before reconciling")
        let reconciler = ScanReconciler(
            context: ModelContext(modelContext.container), history: scanHistory, policy: gracePolicy, holdsUnassignedForDetail: false,
            fetch: reconcilerFetch, dispatcher: dispatcher
        )
        let outcome: ScanReconciler.Outcome
        heldBatches = []
        // Handed over once the rows are reloaded below; a failed or skipped reconcile delivers none.
        defer { deliverHeldBatches() }
        do {
            outcome = try reconciler.reconcile(scan, networkProfileID: profileID, scanDate: now, now: now)
        } catch {
            Logger.discovery.error("Failed to save scanned devices: \(error)")
            return false
        }
        loadPersistedDevices(for: profileID)
        guard case .applied(let answered, let latencies, _) = outcome else { return false }
        presenceRevision += 1
        let inference = DeviceTypeInferenceService()
        for row in discoveredDevices {
            if answered.contains(row.id) {
                // The reconciler's sparkline point went to its own context's copy of the row; only a
                // latency measured this scan is a point.
                if let latency = latencies[row.id] {
                    row.appendLatencySample(latency)
                }
                continue
            }
            Self.fillFromSavedNames(row)
            if row.deviceType == .unknown {
                row.deviceType = inference.inferDeviceType(for: row)
            }
        }
        saveContext("scanned devices")
        loadPersistedDevices(for: profileID)
        return true
    }

    private func saveContext(_ what: String) {
        guard modelContext.hasChanges else { return }
        do { try modelContext.save() } catch {
            Logger.discovery.error("Failed to save \(what, privacy: .public): \(error)")
        }
    }

    /// What `HostnameIdentityPhase` does for a scanned device, for a saved row the scan didn't
    /// find: a guess from its names fills an empty maker or model, ranked as a guess (ADR-022).
    private static func fillFromSavedNames(_ device: LocalDevice) {
        guard let guess = HostnameIdentity.identify(names: [device.hostname, device.resolvedHostname, device.friendlyName]) else { return }
        let fill = guess.fills(
            knownMaker: device.identity.knownMakerForGuessing(macPrefixMaker: device.vendor),
            knownModel: device.identity.withoutSuggestions.model?.value
        )
        device.mergeIdentity(DeviceIdentity(
            maker: IdentityValue(fill.maker, source: .hostnameGuess),
            model: IdentityValue(fill.model, source: .hostnameGuess)
        ))
    }

    /// A saved row or a scan observation as the device match sees it. The name, which
    /// private-MAC rotation compares, is the hostname, else the friendly name.
    private static func matchCandidate(_ device: LocalDevice) -> DeviceMatchCandidate {
        DeviceMatchCandidate(ipAddress: device.ipAddress, macAddress: device.macAddress, name: device.matchName)
    }

    private static func matchCandidate(_ device: LocalDiscoveredDevice) -> DeviceMatchCandidate {
        DeviceMatchCandidate(ipAddress: device.ipAddress, macAddress: device.macAddress, name: device.matchName)
    }

    /// Pings `host` (3 probes, 2s timeout each) via `/sbin/ping` and returns the minimum
    /// observed latency, or `nil` if unreachable. `ShellPingLatencyPhase`'s default
    /// `pinger` — the ADR-003 fallback for devices `ICMPLatencyPhase` didn't cover (E3).
    nonisolated static func shellPing(host: String) async -> Double? {
        let pingService = ShellPingService()
        let result = try? await pingService.ping(host: host, count: 3, timeout: 2)
        return result?.isReachable == true ? result?.minLatency : nil
    }

    /// What every saved row's status means now (#583): each network's last scan, read once, as of
    /// the later of `presenceClock` and the last scan's time.
    func presence() -> PresenceSnapshot {
        _ = presenceRevision
        let now = max(presenceClock(), lastScanClockReading ?? .distantPast)
        return scanHistory.presenceSnapshot(now: now, policy: gracePolicy).withProgressiveLatency(progressiveLatency)
            .withHeld(identity?.heldNetworkIDs ?? [])
    }

    private func readClock() -> Date {
        let now = clock()
        lastScanClockReading = max(now, lastScanClockReading ?? .distantPast)
        return now
    }

    private func loadPersistedDevices(for profileID: UUID?) {
        let devices = fetchDevices(for: profileID)
        discoveredDevices = devices.sorted { $0.lastSeen > $1.lastSeen }
    }

    func fetchDevices(for profileID: UUID?) -> [LocalDevice] {
        let descriptor: FetchDescriptor<LocalDevice>
        if let profileID {
            let predicate = #Predicate<LocalDevice> { $0.networkProfileID == profileID }
            descriptor = FetchDescriptor<LocalDevice>(predicate: predicate)
        } else {
            let predicate = #Predicate<LocalDevice> { $0.networkProfileID == nil }
            descriptor = FetchDescriptor<LocalDevice>(predicate: predicate)
        }

        return (try? modelContext.fetch(descriptor)) ?? []
    }

    /// Maps `ScanEngine` accumulator results to the macOS-local discovery type consumed
    /// by the sparse merge. `nonisolated` and `static` so tests (and the golden-row
    /// equivalence tests in particular) can call it without any coordinator instance.
    nonisolated static func mapDiscoveredDevices(_ devices: [DiscoveredDevice]) -> [LocalDiscoveredDevice] {
        devices.map { device in
            LocalDiscoveredDevice(
                ipAddress: device.ipAddress,
                macAddress: device.macAddress ?? "",
                hostname: device.hostname,
                vendor: device.vendor,
                openPorts: device.openPorts,
                latency: device.latency,
                isCached: device.isCached,
                identity: device.identity
            )
        }
    }

    /// Builds the `ScanContext` for a scan, deriving `hosts` and the subnet filter the
    /// way iOS `DeviceDiscoveryService.makeScanTarget(profile:)` / `makeScanTarget(subnet:)`
    /// do — both platforms share `NetworkProfile` and `NetworkUtilities` in NetMonitorCore.
    /// `requiredInterfaceType` is `nil` (any interface): unlike iOS, a wired Mac must still
    /// be able to discover devices (D15).
    /// The scan's pipeline, fed by this coordinator's Bonjour browser and services. Its Bonjour phase
    /// stops only `browse`, the one its scan or probe started: a late phase must not stop a newer one.
    func makePipeline(stopping browse: UInt64) -> ScanPipeline {
        let bonjourScannerRef = bonjourScanner
        let bonjourProvider: @Sendable () async -> [BonjourServiceInfo] = {
            await MainActor.run {
                bonjourScannerRef.discoveredServices.map {
                    BonjourServiceInfo(name: $0.name, type: $0.type, domain: $0.domain, txtRecord: $0.txtRecords)
                }
            }
        }
        let bonjourStop: @Sendable () async -> Void = {
            await MainActor.run { bonjourScannerRef.stopDiscovery(generation: browse) }
        }
        let nameResolverRef = nameResolver
        return pipelineFactory(ScanPipelineInputs(
            bonjourServiceProvider: bonjourProvider,
            bonjourStopProvider: bonjourStop,
            nameResolver: { ip in await nameResolverRef.resolveName(for: ip) },
            macVendorService: macVendorService,
            portProber: portProber,
            pingRunner: pingRunner
        ))
    }

    func makeScanContext() -> ScanContext? {
        if let profile = networkProfile {
            guard !lacksNetwork(for: profile) else { return nil }
            let hosts = profile.network.hostAddresses(limit: Self.maxHostsPerScan)
            let localIP = NetworkUtilities.detectLocalIPAddress(interface: profile.interfaceName)
            return ScanContext(
                hosts: hosts,
                subnetFilter: { profile.network.contains(ipAddress: $0) },
                localIP: localIP,
                requiredInterfaceType: nil
            )
        }

        guard NetworkUtilities.hasLocalNetwork(localInterfaces()) else { return nil }

        // No active profile yet (e.g. first launch before profile detection completes) —
        // fall back the same way iOS `makeScanTarget(subnet: nil)` does, but pick the
        // interface the same way `ARPScannerService.getLocalNetworkInfo` did rather than
        // assuming `NetworkUtilities`'s "en0" default: not every Mac's primary LAN
        // interface is en0 (e.g. en1 when en0 is inactive/unplugged — see #279).
        let interface = Self.selectFallbackInterface()

        if let interface, let network = NetworkUtilities.detectLocalIPv4Network(interface: interface) {
            let hosts = network.hostAddresses(limit: Self.maxHostsPerScan)
            if !hosts.isEmpty {
                return ScanContext(
                    hosts: hosts,
                    subnetFilter: { network.contains(ipAddress: $0) },
                    localIP: NetworkUtilities.detectLocalIPAddress(interface: interface),
                    requiredInterfaceType: nil
                )
            }
        }

        let subnet = interface.flatMap { NetworkUtilities.detectSubnet(interface: $0) } ?? "192.168.1"
        let localIP = interface.flatMap { NetworkUtilities.detectLocalIPAddress(interface: $0) }
            ?? NetworkUtilities.detectLocalIPAddress()
        var hosts: [String] = []
        hosts.reserveCapacity(254)
        for host in 1...254 {
            let ip = "\(subnet).\(host)"
            if ip != localIP {
                hosts.append(ip)
            }
        }
        return ScanContext(
            hosts: hosts,
            subnetFilter: { $0.hasPrefix(subnet + ".") },
            localIP: localIP,
            requiredInterfaceType: nil
        )
    }

    /// BSD interface names probed, in order, when no `NetworkProfile` is active yet.
    /// Widened from `ARPScannerService.getLocalNetworkInfo`'s `["en0", "en1"]` to
    /// `en0...en9` for the same reason: the primary LAN interface isn't always en0.
    nonisolated private static let fallbackInterfaceCandidates: [String] = (0...9).map { "en\($0)" }

    /// Picks the first candidate interface that currently has a live IPv4 network.
    /// `networkProvider` defaults to the real `NetworkUtilities.detectLocalIPv4Network(interface:)`
    /// but is injectable so this selection logic is unit-testable without real interface
    /// syscalls (see `DeviceDiscoveryCoordinatorTests`).
    nonisolated static func selectFallbackInterface(
        candidates: [String] = DeviceDiscoveryCoordinator.fallbackInterfaceCandidates,
        networkProvider: (String) -> NetworkUtilities.IPv4Network? = { NetworkUtilities.detectLocalIPv4Network(interface: $0) }
    ) -> String? {
        candidates.first { networkProvider($0) != nil }
    }

    /// A batch from the dispatcher: held while a reconcile runs, else handed over at once.
    private func received(_ batch: DeviceEventBatch) {
        if heldBatches != nil {
            heldBatches?.append(batch)
        } else {
            notifyDeviceChanges(batch.events.map(\.change), profileID: batch.networkProfileID)
        }
    }

    private func deliverHeldBatches() {
        let batches = heldBatches ?? []
        heldBatches = nil
        for batch in batches {
            notifyDeviceChanges(batch.events.map(\.change), profileID: batch.networkProfileID)
        }
    }

    /// Subscribes `handler` to every later scan's device changes.
    func addDeviceChangeHandler(_ handler: @escaping DeviceChangeHandler) {
        deviceChangeHandlers.append(handler)
    }

    /// Subscribes `handler` to every later completed scan.
    func addScanCompletedHandler(_ handler: @escaping ScanCompletedHandler) {
        scanCompletedHandlers.append(handler)
    }

    /// Hands `changes` to every subscriber; nothing when there are none.
    func notifyDeviceChanges(_ changes: [DeviceChangeEvent], profileID: UUID?) {
        guard !changes.isEmpty else { return }
        for handler in deviceChangeHandlers {
            handler(changes, profileID)
        }
    }

    private func effectiveProfileID() -> UUID? {
        networkProfile?.id ?? networkProfileManager.activeProfile?.id
    }
}

// swiftlint:enable type_body_length

// MARK: - Testing Support

extension DeviceDiscoveryCoordinator {
    /// Marks a scan as running or not, without scanning, for tests of what waits on scans (#457).
    func setScanningForTesting(_ scanning: Bool) {
        isScanning = scanning
    }
}
