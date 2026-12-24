import Foundation
import os
import Network
import NetworkScanKit
import Synchronization

@MainActor
@Observable
public final class DeviceDiscoveryService: DeviceDiscoveryServiceProtocol {
    /// Shared instance for app-wide use. Prefer injecting via init for testability.
    public static let shared = DeviceDiscoveryService()

    // MARK: - Observable properties (read by SwiftUI on MainActor)

    public private(set) var discoveredDevices: [DiscoveredDevice] = []
    public private(set) var isScanning: Bool = false {
        didSet { Self.scanningNow.withLock { $0 = isScanning } }
    }

    public private(set) var scanProgress: Double = 0
    public private(set) var scanPhase: ScanDisplayPhase = .idle
    public private(set) var lastScanDate: Date?
    /// The last scan that ran to the end, as published with `lastScanDate` (#589).
    public private(set) var completedScanDevices: [DiscoveredDevice] = []
    /// The Mac's answers for the last completed scan, kept apart from its devices (#585).
    public private(set) var completedScanMacSightings: [DiscoveredDevice] = []
    /// The Mac's answers gathered by the running scan, published with it.
    private var pendingMacSightings: [DiscoveredDevice] = []
    /// The token the last completed scan started with (#628).
    public private(set) var completedScanToken: JoinToken?
    /// Called on the main actor when a scan is dropped because its token went stale (#628), with the
    /// network it scanned (nil: the subnet it was asked for): the app schedules a replacement scan.
    /// Raised by both drop points: `finishScan` and `retractScan(_:)`.
    public var onScanDropped: (@MainActor (NetworkProfile?) -> Void)?
    /// Scans dropped so far because the path changed while they ran (#628).
    public private(set) var droppedScanCount = 0
    /// The token `discoveredDevices` was observed under (#628): the running or last scan's, a list
    /// cached this launch keeps its scan's, and one loaded from disk is `.unverified`. A device-row
    /// write from the list checks it (`NetworkJoinClock.isCurrent`) right before it writes.
    public private(set) var discoveredDevicesToken: JoinToken? = .unverified
    /// The token each list in `cachedDevicesByProfileID` was published under this launch.
    private var cachedTokensByKey: [String: JoinToken] = [:]
    /// What the last publish replaced, so a scan dropped after it was published can be retracted.
    private struct Published {
        let lastScanDate: Date?
        let devices: [DiscoveredDevice]
        let macSightings: [DiscoveredDevice]
        let token: JoinToken?
        let profile: NetworkProfile?
        let cacheKey: String
        let cached: [DiscoveredDevice]?
        let cachedToken: JoinToken?
    }

    private var beforeLastPublish: Published?
    /// The network the last completed scan scanned; nil for a subnet scan.
    private var completedScanProfile: NetworkProfile?
    private static let logger = Logger(subsystem: "com.netmonitor", category: "discovery")
    private let joinClock: NetworkJoinClock
    /// How long a scan asked for after a stop waits for the stopped scan to leave.
    private let stoppedScanGrace: Duration
    /// What a scan does around its phases that leaves the process; tests pass `.isolated`.
    private let surroundings: ScanSurroundings
    /// The scan's phases; tests pass a fixture (#628).
    private let pipelineFactory: @MainActor (BonjourDiscoveryService, GatewayNameResolver) -> ScanPipeline

    // MARK: - Private scan filter / target types

    private enum ScanFilter {
        case prefix(String)
        case network(NetworkUtilities.IPv4Network)

        func contains(ipAddress: String) -> Bool {
            switch self {
            case .prefix(let prefix):
                return ipAddress.hasPrefix(prefix + ".")
            case .network(let network):
                return network.contains(ipAddress: ipAddress)
            }
        }
    }

    private struct ScanTarget {
        let hosts: [String]
        let filter: ScanFilter
    }

    // MARK: - Private state

    /// For tests: runs after a scan has read its devices and before it publishes them.
    var afterDeviceSnapshot: (@MainActor () async -> Void)?
    private let macConnectionService: (any MacConnectionServiceProtocol)?
    private let userDefaults: UserDefaults

    private var scanTask: Task<Void, Never>?
    /// The reservation `scanTask` runs.
    private var scanTaskScan = 0
    /// Scans whose task has not ended yet: the running one, and any stopped one still winding down.
    private var unfinished: Set<Int> = []
    /// Who waits for a scan's task to end (`wait(forScan:atMost:)`), by reservation.
    private var leaveWaiters: [Int: [UUID: AsyncStream<Void>.Continuation]] = [:]
    /// The latest scan to take the scan slot (`reserveScan`).
    private var reservedScan = 0
    /// Who waits to hear what became of each scan, by reservation (`answer`).
    private var callers: [Int: CheckedContinuation<ScanOutcome, Never>] = [:]
    /// How many times the phone has joined another network (`rescanAfterNetworkChange`).
    private var networkChanges = 0
    /// The network of the scan holding the slot, until it ends or is stopped.
    private var scanningProfile: NetworkProfile?
    private var cachedDevicesByProfileID: [String: [DiscoveredDevice]] = [:]
    private var progressCoalescer = ScanProgressCoalescer()

    private static let deviceCacheStorageKey = "netmonitor.deviceCacheByProfileID"

    public init(
        macConnectionService: (any MacConnectionServiceProtocol)? = nil,
        userDefaults: UserDefaults = .standard,
        joinClock: NetworkJoinClock = .shared,
        stoppedScanGrace: Duration = .seconds(5),
        surroundings: ScanSurroundings = .live,
        pipelineFactory: (@MainActor (BonjourDiscoveryService, GatewayNameResolver) -> ScanPipeline)? = nil
    ) {
        self.surroundings = surroundings
        self.joinClock = joinClock
        self.stoppedScanGrace = stoppedScanGrace
        self.pipelineFactory = pipelineFactory ?? { Self.makePipeline(bonjourService: $0, nameResolver: $1) }
        self.macConnectionService = macConnectionService
        self.userDefaults = userDefaults
        loadCachedDevices()
    }

    private let maxHostsPerScan = 1024

    /// Devices are cached per network. A profile's id is per network (see
    /// `NetworkProfileManager.resolveLocalNetworkID`); a scan without a profile is keyed by
    /// the network it covers, so it never hands one network's devices to another.
    nonisolated private func cacheKey(for profile: NetworkProfile?, target: ScanTarget) -> String {
        profile?.id.uuidString ?? Self.autoCacheKey(for: target.filter)
    }

    nonisolated private static func autoCacheKey(for filter: ScanFilter) -> String {
        switch filter {
        case .prefix(let prefix):
            return "auto|\(prefix)"
        case .network(let network):
            return "auto|\(NetworkUtilities.uint32ToIPv4(network.networkAddress))/\(network.prefixLength)"
        }
    }

    /// Copies `device` with `profileID`. Mid-scan snapshots pass `keepCached: false` so rows
    /// don't show "Cached" before ICMP has had a chance to answer (#378).
    nonisolated static func withProfile(_ device: DiscoveredDevice, profileID: UUID?, keepCached: Bool = true) -> DiscoveredDevice {
        DiscoveredDevice(
            id: device.id,
            ipAddress: device.ipAddress,
            hostname: device.hostname,
            vendor: device.vendor,
            macAddress: device.macAddress,
            latency: device.latency,
            discoveredAt: device.discoveredAt,
            source: device.source,
            networkProfileID: profileID,
            isCached: keepCached && device.isCached,
            identity: device.identity,
            bonjourClaims: device.bonjourClaims
        )
    }

    /// The devices a completed scan publishes and persists. An empty scan keeps the previous
    /// list, marked cached: nothing answered, so those devices may have left (#378).
    nonisolated static func finalDevices(scanned: [DiscoveredDevice], previous: [DiscoveredDevice]) -> [DiscoveredDevice] {
        guard scanned.isEmpty else { return scanned }
        return previous.map { $0.withCached(true) }
    }

    private func loadCachedDevices() {
        guard let data = userDefaults.data(forKey: Self.deviceCacheStorageKey),
              let decoded = try? JSONDecoder().decode([String: [DiscoveredDevice]].self, from: data) else {
            return
        }
        cachedDevicesByProfileID = decoded
    }

    private func persistCachedDevices() {
        guard let data = try? JSONEncoder().encode(cachedDevicesByProfileID) else { return }
        userDefaults.set(data, forKey: Self.deviceCacheStorageKey)
    }

    // MARK: - Batched UI update helpers

    /// Flush accumulated devices and progress to UI.
    /// Nothing is published once the scan was stopped or lost the slot while its devices were read.
    private func flushToMainActor(
        _ scan: Int,
        from engine: ScanEngine,
        token: JoinToken,
        progress: Double? = nil,
        phase: ScanDisplayPhase? = nil,
        profileID: UUID? = nil
    ) async {
        let devices = await engine.accumulator.snapshot().map { Self.withProfile($0, profileID: profileID) }
        await afterDeviceSnapshot?()
        guard !Task.isCancelled, holdsSlot(scan) else { return }
        self.discoveredDevices = devices
        self.discoveredDevicesToken = token
        if let progress {
            self.scanProgress = progress
        }
        if let phase {
            self.scanPhase = phase
        }
    }

    // MARK: - Public API

    public func scanNetwork(subnet: String? = nil) async {
        _ = await runScan(subnet: subnet, profile: nil)
    }

    public func scanNetwork(profile: NetworkProfile?) async {
        _ = await runScan(subnet: nil, profile: profile)
    }

    /// Scans `profile`'s network and returns what became of this scan. It returns as soon as that
    /// is known: when the scan ends, or when it is stopped or a network change takes its slot,
    /// which may be before its task has left (#718).
    public func scan(profile: NetworkProfile?) async -> ScanOutcome {
        await runScan(subnet: nil, profile: profile)
    }

    /// `token` is the path the scan was asked for on (#628), taken when it took the slot.
    private func performScan(_ scan: Int, token: JoinToken, subnet: String? = nil, profile: NetworkProfile? = nil) async -> ScanOutcome {
        defer { releaseScan(scan) }
        // Stopped, or ended by a network change, while it waited for a stopped scan to leave.
        guard !Task.isCancelled else { return .stopped }
        // The phone joined another network, or the app resumed, during that wait: the addresses
        // asked for may be another network's now, so nothing is probed. Dropped, and replaced.
        guard joinClock.isCurrent(token) else {
            Self.logger.notice("Scan dropped: the network path changed before it started")
            droppedScanCount += 1
            onScanDropped?(profile)
            return .dropped
        }
        return await probe(scan, token: token, subnet: subnet, profile: profile)
    }

    private func probe(_ scan: Int, token: JoinToken, subnet: String?, profile: NetworkProfile?) async -> ScanOutcome {
        let scanTarget: ScanTarget
        if let profile {
            scanTarget = makeScanTarget(profile: profile)
        } else {
            scanTarget = makeScanTarget(subnet: subnet)
        }
        let cacheKey = cacheKey(for: profile, target: scanTarget)
        // Only cached devices inside the network being scanned. A cache saved by an older
        // build, when every Wi-Fi network shared one id, can hold another network's devices.
        let staleDevices = (cachedDevicesByProfileID[cacheKey] ?? []).filter {
            scanTarget.filter.contains(ipAddress: $0.ipAddress)
        }
        let profileID = profile?.id

        // Its own engine and accumulator: a phase of a stopped scan can still be running, and
        // what it finds late must not reach this scan's devices.
        let engine = ScanEngine()
        scanProgress = 0
        scanPhase = .arpScan
        discoveredDevices = staleDevices
        discoveredDevicesToken = cachedTokensByKey[cacheKey] ?? .unverified
        progressCoalescer = ScanProgressCoalescer()

        // If paired with Mac, kick off its scan early (it runs in parallel)
        let macConnected = macConnectionService?.connectionState.isConnected ?? false
        if macConnected {
            await macConnectionService?.send(command: CommandPayload(action: .scanDevices))
        }
        guard !Task.isCancelled else { return .stopped }

        // Start Bonjour discovery early — runs during ARP + TCP phases
        let bonjourService = BonjourDiscoveryService()
        surroundings.startBonjour(bonjourService)
        defer { bonjourService.stopDiscovery() }

        // Build ScanContext — use the profile's interface for local IP detection
        let filter = scanTarget.filter
        let interfaceName = (profile?.interfaceName.isEmpty == false) ? (profile?.interfaceName ?? "en0") : "en0"
        let context = ScanContext(
            hosts: scanTarget.hosts,
            subnetFilter: { filter.contains(ipAddress: $0) },
            localIP: NetworkUtilities.detectLocalIPAddress(interface: interfaceName),
            requiredInterfaceType: .wifi
        )

        // Names through the gateway's DNS too: a VPN's DNS (Tailscale) knows no LAN names.
        let nameResolver = surroundings.nameResolver(interfaceName)

        let pipeline = pipelineFactory(bonjourService, nameResolver)

        // Run the scan engine
        let engineRef = engine
        // The closure runs on the main actor itself: Swift 6.1 rejects sending the weak `self`
        // into `MainActor.run` from a nonisolated closure (#535).
        _ = await engineRef.scan(pipeline: pipeline, context: context) { @MainActor [weak self] progress, phaseID in
            // A stopped scan's late progress does not count against the next scan's coalescer.
            guard let self, self.holdsSlot(scan), self.progressCoalescer.shouldPublish(
                progress: progress, phase: phaseID.rawValue, timestamp: ProcessInfo.processInfo.systemUptime
            ) else { return }

            let snapshot = await engineRef.accumulator.snapshot()
            // A stopped scan publishes nothing more, whatever task the engine reports progress on.
            guard self.holdsSlot(scan) else { return }
            self.scanProgress = progress
            self.discoveredDevices = snapshot.map { Self.withProfile($0, profileID: profileID, keepCached: false) }
            self.discoveredDevicesToken = token
            if let phase = ScanDisplayPhase(phaseID: phaseID) {
                self.scanPhase = phase
            }
        }

        guard !Task.isCancelled else { return .stopped }

        // Phase: Mac companion merge
        scanPhase = .companion
        scanProgress = 0.90

        let macStillConnected = macConnectionService?.connectionState.isConnected ?? false
        // An inventory Mac sends its list after each of its own scans (#585): no request, no wait.
        if macStillConnected, macConnectionService?.macOffersInventory != true {
            await macConnectionService?.send(command: CommandPayload(action: .refreshDevices))
            try? await Task.sleep(for: .seconds(1))
        }
        guard !Task.isCancelled else { return .stopped }
        await mergeCompanionDevices(filter: scanTarget.filter, profile: profile, macConnected: macStillConnected, into: engine.accumulator)
        await surroundings.identify(context, nameResolver, engine.accumulator)
        guard !Task.isCancelled, holdsSlot(scan) else { return .stopped }
        await flushToMainActor(scan, from: engine, token: token, progress: 0.95, profileID: profileID)

        // Final sort and flush
        let sorted = await engine.accumulator.sortedSnapshot().map { Self.withProfile($0, profileID: profileID) }
        // Stopped during the companion merge or identity steps, or while its devices were read:
        // not a finished scan (#582).
        guard !Task.isCancelled, holdsSlot(scan) else { return .stopped }
        let result = Self.finalDevices(scanned: sorted, previous: staleDevices)
        return finishScan(result, restoring: staleDevices, cacheKey: cacheKey, token: token, profile: profile)
    }

    /// Publishes a finished scan, unless a path update or resume happened since it started (#628):
    /// then its devices may be another network's, so it is not published, cached or saved, and the
    /// list goes back to `previous`, with the token it was published under. The check and the
    /// publish run in one main-actor block.
    private func finishScan(
        _ result: [DiscoveredDevice], restoring previous: [DiscoveredDevice], cacheKey: String, token: JoinToken, profile: NetworkProfile?
    ) -> ScanOutcome {
        guard joinClock.isCurrent(token) else {
            Self.logger.notice("Scan dropped: the network path changed while it ran")
            discoveredDevices = previous
            discoveredDevicesToken = cachedTokensByKey[cacheKey] ?? .unverified
            droppedScanCount += 1
            onScanDropped?(profile)
            return .dropped
        }
        publishCompletedScan(result, cacheKey: cacheKey, token: token, profile: profile)
        // Read in the same main-actor turn as the publish: this scan's own.
        return .finished(FinishedScan(date: lastScanDate ?? Date(), token: token, devices: completedScanDevices))
    }

    /// Whether the last completed scan's token is still current (#628): a caller stamps "last
    /// scanned" or counts a scan only then. False before any scan has completed.
    public var lastScanIsCurrent: Bool {
        joinClock.isCurrent(completedScanToken)
    }

    /// Retracts the scan published under `token` when its token went stale before it was saved
    /// (#628): its last scan date, completed list, list and cache go back to what they were, and the
    /// scan counts as dropped (`droppedScanCount`, `onScanDropped`). False, and nothing changes, when
    /// `token` isn't the last published scan's or is still current.
    @discardableResult
    public func retractScan(_ token: JoinToken) -> Bool {
        guard token == completedScanToken, !joinClock.isCurrent(token), let before = beforeLastPublish else { return false }
        Self.logger.notice("Scan dropped: the network path changed before it was saved")
        let profile = completedScanProfile
        lastScanDate = before.lastScanDate
        completedScanDevices = before.devices
        completedScanMacSightings = before.macSightings
        completedScanToken = before.token
        completedScanProfile = before.profile
        cachedDevicesByProfileID[before.cacheKey] = before.cached
        cachedTokensByKey[before.cacheKey] = before.cachedToken
        persistCachedDevices()
        // Only while the list is still this scan's: a network change may have cleared it since.
        if discoveredDevicesToken == token {
            (discoveredDevices, discoveredDevicesToken) = (before.cached ?? [], before.cachedToken ?? .unverified)
        }
        beforeLastPublish = nil
        droppedScanCount += 1
        onScanDropped?(profile)
        return true
    }

    /// Publishes a scan that ran to the end. Only such a scan moves `lastScanDate` and
    /// `completedScanDevices`: a stopped one leaves a partial list (#582, #589).
    private func publishCompletedScan(_ result: [DiscoveredDevice], cacheKey: String, token: JoinToken, profile: NetworkProfile?) {
        beforeLastPublish = Published(
            lastScanDate: lastScanDate, devices: completedScanDevices, macSightings: completedScanMacSightings, token: completedScanToken,
            profile: completedScanProfile, cacheKey: cacheKey, cached: cachedDevicesByProfileID[cacheKey], cachedToken: cachedTokensByKey[cacheKey]
        )
        completedScanProfile = profile
        discoveredDevices = result
        cachedDevicesByProfileID[cacheKey] = result
        persistCachedDevices()
        scanProgress = 1.0
        scanPhase = .done
        completedScanDevices = result
        completedScanMacSightings = pendingMacSightings
        completedScanToken = token
        discoveredDevicesToken = token
        cachedTokensByKey[cacheKey] = token
        lastScanDate = Date()
    }

    /// The standard pipeline, fed by this scan's Bonjour browser.
    private static func makePipeline(bonjourService: BonjourDiscoveryService, nameResolver: GatewayNameResolver) -> ScanPipeline {
        ScanPipeline.standard(
            bonjourServiceProvider: {
                await MainActor.run {
                    bonjourService.discoveredServices.map {
                        BonjourServiceInfo(name: $0.name, type: $0.type, domain: $0.domain, txtRecord: $0.txtRecords)
                    }
                }
            },
            bonjourStopProvider: {
                await MainActor.run { bonjourService.stopDiscovery() }
            },
            nameResolver: { await nameResolver.resolve(ipAddress: $0) },
            // Run after the companion merge instead (identifyDevices).
            includeHostnameIdentity: false
        )
    }

    /// Ends the running scan. `isScanning` turns false at once, and the scan publishes nothing more
    /// (`holdsSlot`). A scan asked for meanwhile waits for its task to leave (`runScan`).
    public func stopScan() {
        if isScanning {
            answer(reservedScan, .stopped)
        }
        isScanning = false
        scanningProfile = nil
        scanTask?.cancel()
    }

    public func cachedDevices(for profile: NetworkProfile?) -> [DiscoveredDevice] {
        // Views read this often, so build only the filter, not the host list.
        let filter: ScanFilter = profile.map { .network($0.network) } ?? makeScanTarget(subnet: nil).filter
        let key = profile?.id.uuidString ?? Self.autoCacheKey(for: filter)
        return (cachedDevicesByProfileID[key] ?? []).filter { filter.contains(ipAddress: $0.ipAddress) }
    }

    // MARK: - Scan Target Planning

    nonisolated private func makeScanTarget(profile: NetworkProfile) -> ScanTarget {
        let hosts = profile.network.hostAddresses(limit: maxHostsPerScan)
        return ScanTarget(hosts: hosts, filter: .network(profile.network))
    }

    nonisolated private func makeScanTarget(subnet: String?) -> ScanTarget {
        let localIP = NetworkUtilities.detectLocalIPAddress()

        if let subnet, !subnet.isEmpty {
            return ScanTarget(
                hosts: hostsForSubnetPrefix(subnet, excluding: localIP),
                filter: .prefix(subnet)
            )
        }

        if let network = NetworkUtilities.detectLocalIPv4Network() {
            let hosts = network.hostAddresses(limit: maxHostsPerScan)
            if !hosts.isEmpty {
                return ScanTarget(hosts: hosts, filter: .network(network))
            }
        }

        let fallbackSubnet = NetworkUtilities.detectSubnet() ?? "192.168.1"
        return ScanTarget(
            hosts: hostsForSubnetPrefix(fallbackSubnet, excluding: localIP),
            filter: .prefix(fallbackSubnet)
        )
    }

    nonisolated private func hostsForSubnetPrefix(_ subnet: String, excluding ipToSkip: String?) -> [String] {
        var hosts: [String] = []
        hosts.reserveCapacity(254)

        for host in 1...254 {
            let ip = "\(subnet).\(host)"
            if ip != ipToSkip {
                hosts.append(ip)
            }
        }

        return hosts
    }
}

// MARK: - Mac Companion Merge

extension DeviceDiscoveryService {

    /// The oldest a Mac's device list may be and still count as the devices answering now (#598).
    nonisolated public static let companionListFreshness: TimeInterval = 120

    /// The paired Mac's devices as this scan's sightings, and whether they are fresh: only while the
    /// Mac is connected and its list arrived within `companionListFreshness`. A stale list (the Mac
    /// disconnected, or its list is old) is left out of the scan (`mergeCompanion`) (#598). A device
    /// with `members` (a Mac with #594 PR2) gives one sighting per interface that answered the Mac's
    /// latest scan, when that scan is newer than `ownLastScan` (this phone's own last scan of the
    /// network); a newly received list is not proof of a new scan. The Mac's scan is placed on this
    /// phone's clock as `receivedAt - scanAge`, never by comparing the two devices' clocks (#619).
    /// A list that carries `network` is an `inventory.v1` Mac's (#585) and adds nothing to the scan,
    /// whatever its heartbeat said yet: its answers refresh existing rows apart (`inventorySightings`).
    nonisolated public static func companionSightings(
        list: DeviceListPayload?,
        receivedAt: Date?,
        macConnected: Bool,
        now: Date,
        includes: (String) -> Bool,
        profileID: UUID?,
        ownLastScan: Date? = nil
    ) -> (devices: [DiscoveredDevice], fresh: Bool) {
        guard let list, list.network == nil else { return ([], false) }
        let fresh = macConnected && receivedAt.map { now.timeIntervalSince($0) < companionListFreshness } == true
        func sighting(ipAddress: String, macAddress: String?, of device: DeviceInfo, named: Bool = true) -> DiscoveredDevice {
            DiscoveredDevice(
                ipAddress: ipAddress,
                hostname: named ? device.hostname : nil,
                vendor: device.vendor,
                macAddress: (macAddress ?? "").isEmpty ? nil : macAddress,
                latency: nil,
                discoveredAt: receivedAt ?? now,
                source: .macCompanion,
                networkProfileID: profileID
            )
        }
        let devices = list.devices.flatMap { device -> [DiscoveredDevice] in
            // A Mac before #594 PR2: the device's one address, when it answered the Mac's latest scan.
            guard let members = device.members else {
                return device.isOnline && includes(device.ipAddress)
                    ? [sighting(ipAddress: device.ipAddress, macAddress: device.macAddress, of: device)] : []
            }
            // Each interface that answered a Mac scan newer than the phone's own (#594 PR2), with
            // the Mac's scan placed on this phone's clock by its age when sent (#619).
            return members.filter { member in
                // A negative, non-finite or absurd age is rejected, never read as a scan at sending
                // (#585 review): a Mac whose clock went back would renew its old answers.
                if member.scanAge != nil, MacInventory.validAge(member.scanAge) == nil {
                    return false
                }
                let scannedHere = MacInventory.validAge(member.scanAge).map { (receivedAt ?? now).addingTimeInterval(-$0) }
                return member.answeredLatestScan && includes(member.ipAddress)
                    && (ownLastScan.map { own in scannedHere.map { $0 > own } ?? false } ?? true)
            }.map { member in
                // The device's name is its primary's: another interface's sighting carries none, so
                // one without a MAC still matches the phone's own row at its address (#619).
                let isPrimary = member.isPrimary ?? (members.count == 1)
                return sighting(ipAddress: member.ipAddress, macAddress: member.macAddress, of: device, named: isPrimary)
            }
        }
        return (devices, fresh)
    }

    /// The paired Mac's devices for this scan: an older Mac's list merged into the scan when fresh
    /// (`companionSightings`); an inventory Mac's answers kept apart for the reconciler, only while
    /// its inventory is live for the scanned network (#585).
    private func mergeCompanionDevices(
        filter: ScanFilter, profile: NetworkProfile?, macConnected: Bool, into accumulator: ScanAccumulator
    ) async {
        let list = macConnectionService?.lastDeviceList, receivedAt = macConnectionService?.lastDeviceListReceivedAt
        let ownLastScan = ScanHistory().lastScanTime(for: profile?.id)
        pendingMacSightings = []
        if let list, list.network != nil {
            // The phone's current network, not the scanned or selected profile (#624).
            pendingMacSightings = profile.map { scanned in
                Self.inventoryMacSightings(
                    list: list, receivedAt: receivedAt, link: macConnected ? macConnectionService?.linkPath : nil,
                    current: NetworkProfileManager.currentProfile(), scanned: scanned, gateway: NetworkUtilities.detectRoutedGateway(),
                    ownLastScan: ownLastScan, now: Date()
                )
            } ?? []
            return
        }
        await Self.mergeCompanion(
            Self.companionSightings(
                list: list, receivedAt: receivedAt, macConnected: macConnected, now: Date(), includes: { filter.contains(ipAddress: $0) },
                profileID: profile?.id, ownLastScan: ownLastScan
            ),
            into: accumulator
        )
    }

    /// An inventory Mac's answers for a scan of `scanned` (#585, #624): only while its inventory is live
    /// for the network the phone is on now (`current`), and `scanned` is that network.
    nonisolated public static func inventoryMacSightings( // swiftlint:disable:this function_parameter_count
        list: DeviceListPayload, receivedAt: Date?, link: CompanionLinkPath?, current: NetworkProfile?, scanned: NetworkProfile,
        gateway: String?, ownLastScan: Date?, now: Date
    ) -> [DiscoveredDevice] {
        guard let receivedAt else { return [] }
        let availability = MacInventory.availability(
            list: list, receivedAt: receivedAt, link: link, phone: current.map { PhoneNetwork(profile: $0, gatewayIP: gateway) },
            viewing: scanned.id, presence: PresenceSnapshot(lastScans: [:], now: now)
        )
        return inventorySightings(list: list, availability: availability, receivedAt: receivedAt, profileID: scanned.id, ownLastScan: ownLastScan)
    }

    /// An inventory Mac's answers as sightings (#585): each interface that answered the Mac's latest
    /// scan, when that scan is newer than the phone's own, only while the inventory is live. They
    /// refresh existing rows (`ScanReconciler.reconcile(_:macSightings:…)`) and never join the scan.
    nonisolated public static func inventorySightings(
        list: DeviceListPayload, availability: MacInventory.Availability, receivedAt: Date, profileID: UUID?, ownLastScan: Date?
    ) -> [DiscoveredDevice] {
        guard case .live(let inventory) = availability, ownLastScan.map({ inventory.scanTime > $0 }) ?? true else { return [] }
        return list.devices.flatMap { device in
            (device.members ?? []).filter(\.answeredLatestScan).map { member in
                let isPrimary = member.isPrimary ?? (device.members?.count == 1)
                return DiscoveredDevice(
                    ipAddress: member.ipAddress, hostname: isPrimary ? device.hostname : nil, vendor: nil,
                    macAddress: (member.macAddress ?? "").isEmpty ? nil : member.macAddress, latency: nil, discoveredAt: receivedAt,
                    source: .macCompanion, networkProfileID: profileID
                )
            }
        }
    }

    /// Adds the Mac's devices to a scan as answers when its list is fresh. A stale list adds nothing:
    /// merging it, even unconfirmed, would lend a device the Mac saw before (its MAC, name, maker) to
    /// whatever the phone finds at that address now, such as another device DHCP gave it to (#598).
    /// A device only the stale list has is simply absent, which saved presence counts as a miss.
    nonisolated public static func mergeCompanion(
        _ sightings: (devices: [DiscoveredDevice], fresh: Bool),
        into accumulator: ScanAccumulator
    ) async {
        guard sightings.fresh else { return }
        for device in sightings.devices {
            await accumulator.upsert(device)
        }
    }
}

// MARK: - Scan state for any thread (#642)

extension DeviceDiscoveryService {
    /// Whether the phone's scan runs now, readable from any thread: the identity route checks it at
    /// the send itself (#642). The app runs one discovery service, so this is its `isScanning`.
    nonisolated static let scanningNow = Mutex(false)
    nonisolated public static var isScanningNow: Bool { scanningNow.withLock { $0 } }
}

// MARK: - One scan at a time

extension DeviceDiscoveryService {
    /// Takes the one scan slot, before the scan's task exists or anything is awaited: a request
    /// made while the scan is still on its way to the engine is ignored like any other made during
    /// a scan, instead of running a second pipeline beside it (#718). Nil while a
    /// scan holds the slot. The number names the scan, so only it gives the slot back.
    private func reserveScan() -> Int? {
        guard !isScanning else { return nil }
        isScanning = true
        reservedScan += 1
        return reservedScan
    }

    public func scanIsCurrent(_ scan: FinishedScan) -> Bool {
        joinClock.isCurrent(scan.token)
    }

    /// Takes the slot and runs the scan, after a stopped scan still winding down has left: that one
    /// is cancelled but may be in a step that takes a while to notice. Each scan has its own engine,
    /// and a stopped one publishes nothing, so the wait only keeps two scans from probing at once; it
    /// ends after `stoppedScanGrace` whatever the stopped scan does.
    private func runScan(subnet: String?, profile: NetworkProfile?) async -> ScanOutcome {
        guard let scan = reserveScan() else { return .notStarted }
        scanningProfile = profile
        let leaving = scanTask.map { _ in scanTaskScan }
        let grace = stoppedScanGrace
        let token = joinClock.token(for: profile?.id)
        unfinished.insert(scan)
        scanTaskScan = scan
        // The caller waits for the scan's outcome, not for its task: a scan that is stopped or
        // ended by a network change answers at once, even when its task is held in a step that
        // doesn't notice the cancel.
        return await withCheckedContinuation { caller in
            callers[scan] = caller
            scanTask = Task {
                await self.wait(forScan: leaving, atMost: grace)
                let outcome = await self.performScan(scan, token: token, subnet: subnet, profile: profile)
                self.answer(scan, outcome)
                self.taskEnded(scan)
            }
        }
    }

    /// Tells the caller of `scan` what became of it, once: by the scan itself when it ends, or
    /// earlier by whoever takes the slot from it. A later answer for the same scan does nothing.
    private func answer(_ scan: Int, _ outcome: ScanOutcome) {
        callers.removeValue(forKey: scan)?.resume(returning: outcome)
    }

    /// Returns once the task of `scan` has ended or `limit` has passed, whichever is first: a
    /// stopped scan held in a step with no timeout of its own (a command to the Mac) must not keep
    /// the next scan, and the scan button, waiting forever. The stopped scan publishes nothing
    /// either way. Nothing is left waiting on the stuck task afterwards.
    private func wait(forScan scan: Int?, atMost limit: Duration) async {
        guard let scan, unfinished.contains(scan) else { return }
        let (ended, signal) = AsyncStream<Void>.makeStream()
        let waiter = UUID()
        leaveWaiters[scan, default: [:]][waiter] = signal
        let timer = Task {
            try? await Task.sleep(for: limit)
            signal.yield()
        }
        for await _ in ended {
            break
        }
        timer.cancel()
        leaveWaiters[scan]?[waiter] = nil
        if leaveWaiters[scan]?.isEmpty == true {
            leaveWaiters[scan] = nil
        }
    }

    /// The task of `scan` has ended: whoever waited for it to leave goes on.
    private func taskEnded(_ scan: Int) {
        unfinished.remove(scan)
        leaveWaiters.removeValue(forKey: scan)?.values.forEach { $0.yield() }
    }

    /// Whether `scan` is the running scan: false once it is stopped or a later scan has the slot.
    /// A scan whose caller has been answered (ended by a network change that still waits for its
    /// task to leave) keeps the slot taken but may publish nothing more.
    private func holdsSlot(_ scan: Int) -> Bool {
        isScanning && reservedScan == scan && callers[scan] != nil
    }

    /// Gives the slot back, unless a later scan has taken it: a stopped scan still winding down
    /// when the next one was asked for leaves that one's state alone.
    private func releaseScan(_ scan: Int) {
        guard reservedScan == scan else { return }
        isScanning = false
        scanPhase = .idle
        scanTask = nil
        scanningProfile = nil
    }

    /// Called when the device has joined a different network: drops the old network's
    /// devices from the list, lets a scan of the old network wind down,
    /// then scans the new one. The old network's devices stay in its cache for next time.
    ///
    /// Changes that arrive while one waits share its wait, and only the last network joined is
    /// scanned. Whatever scan holds the slot when the wait ends is ended too (another change's, or
    /// one that was waiting its turn), so no two scans hold the slot at once (#718).
    ///
    /// With `scans` false (Wi-Fi was left for cellular) all but the new scan is done.
    public func rescanAfterNetworkChange(profile: NetworkProfile?, scans: Bool = true) async {
        networkChanges += 1
        let change = networkChanges
        while let running = scanTask {
            // A manual network's scan is not replaced by the scan of the network joined: it counts
            // as dropped, so its caller leaves no trace of it and it gets its own replacement (#628).
            if isScanning, let interrupted = scanningProfile, !(interrupted.isLocal && interrupted.discoveryMethod == .auto) {
                scanningProfile = nil
                droppedScanCount += 1
                onScanDropped?(interrupted)
                answer(reservedScan, .dropped)
            }
            // Its caller hears now, whatever its task does.
            answer(reservedScan, .stopped)
            running.cancel()
            await wait(forScan: scanTaskScan, atMost: stoppedScanGrace)
            guard change == networkChanges else { return }
            // Still there after the wait: held in a step with no timeout of its own (a command to
            // the Mac). It is let go of; cancelled and without the slot, it publishes nothing.
            if scanTask == running {
                scanTask = nil
            }
        }
        // No scan's task is left, and nothing was awaited since: the slot is free to take.
        isScanning = false
        discoveredDevices = []
        discoveredDevicesToken = .unverified
        scanProgress = 0
        scanPhase = .idle
        guard scans else { return }
        await scanNetwork(profile: profile)
    }
}

/// What a scan does around its phases that leaves the process: Bonjour browsing, name lookups
/// through the system and the gateway, and the UniFi inventory (#718). Tests pass `.isolated`, so
/// a scan of a fixture pipeline sends nothing.
public struct ScanSurroundings: Sendable {
    let startBonjour: @MainActor @Sendable (BonjourDiscoveryService) -> Void
    let nameResolver: @Sendable (_ interface: String) -> GatewayNameResolver
    /// Identity after the Mac companion's devices are merged: the enrolled UniFi controller's
    /// list, then guesses from names, asking DNS for devices whose names don't identify them.
    /// iOS runs the hostname step here instead of in the pipeline, so a guess sees the
    /// companion's makers and names, and companion-only devices get a lookup (ADR-022).
    let identify: @Sendable (ScanContext, GatewayNameResolver, ScanAccumulator) async -> Void

    public static let live = ScanSurroundings(
        startBonjour: { $0.startDiscovery() },
        nameResolver: { GatewayNameResolver(interface: $0) },
        identify: { context, nameResolver, accumulator in
            await UniFiInventoryPhase().execute(context: context, accumulator: accumulator) { _ in }
            await HostnameIdentityPhase(lookUpName: { await nameResolver.resolve(ipAddress: $0) })
                .execute(context: context, accumulator: accumulator) { _ in }
        }
    )

    /// No browsing, no lookups, no inventory.
    public static let isolated = ScanSurroundings(
        startBonjour: { _ in },
        nameResolver: { _ in GatewayNameResolver(system: { _ in nil }, gateway: { nil }, query: { _, _ in nil }) },
        identify: { _, _, _ in }
    )
}
