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
    /// The token the last completed scan started with (#628).
    public private(set) var completedScanToken: JoinToken?
    /// Called on the main actor when a scan is dropped because its token went stale (#628), with the
    /// network it scanned (nil: the subnet it was asked for): the app schedules a replacement scan.
    /// Raised by both drop points: `finishScan` and `retractScan(_:)`.
    public var onScanDropped: (@MainActor (NetworkProfile?) -> Void)?
    /// Scans dropped so far because the path changed while they ran (#628).
    public private(set) var droppedScanCount = 0
    /// Whether the last scan asked for was refused because there is no local network (#777).
    public private(set) var lastScanLackedNetwork = false
    /// For tests: the interfaces that decision reads.
    var localInterfaces: () -> [NetworkUtilities.InterfaceIPv4] = NetworkUtilities.upInterfaceIPv4s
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
    /// The scan's phases; tests pass a fixture (#628).
    private let pipelineFactory: (@MainActor (BonjourDiscoveryService, GatewayNameResolver) -> ScanPipeline)?
    private let companionSendDeadline: Duration
    private let postScanDeadline: Duration
    private let enrich: @Sendable (ScanContext, ScanAccumulator, GatewayNameResolver) async -> Void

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

    @MainActor
    private final class ScanAttempt {
        // A stopped or timed-out phase may still write into this accumulator.
        // Each new scan starts with its own engine and progress owner.
        let engine = ScanEngine()
        var macSightings: [DiscoveredDevice] = []
        var progressCoalescer = ScanProgressCoalescer()
    }

    private var scanAttempt: ScanAttempt?
    private let macConnectionService: (any MacConnectionServiceProtocol)?
    private let userDefaults: UserDefaults

    private var scanTask: Task<Void, Never>?
    private var networkChangeRequest: UInt64 = 0
    /// For tests: the scan's Bonjour browser, started even with a fixture pipeline.
    var bonjourFactory: (@MainActor () -> BonjourDiscoveryService)?
    private var cachedDevicesByProfileID: [String: [DiscoveredDevice]] = [:]

    private static let deviceCacheStorageKey = "netmonitor.deviceCacheByProfileID"

    public convenience init(
        macConnectionService: (any MacConnectionServiceProtocol)? = nil,
        userDefaults: UserDefaults = .standard,
        joinClock: NetworkJoinClock = .shared,
        unifiInventory: any UniFiNetworkServiceProtocol = UniFiNetworkService(),
        pipelineFactory: (@MainActor (BonjourDiscoveryService, GatewayNameResolver) -> ScanPipeline)? = nil
    ) {
        self.init(
            macConnectionService: macConnectionService, userDefaults: userDefaults, joinClock: joinClock,
            postScanDeadline: .seconds(45), unifiInventory: unifiInventory, pipelineFactory: pipelineFactory
        )
    }

    public init(
        macConnectionService: (any MacConnectionServiceProtocol)? = nil,
        userDefaults: UserDefaults = .standard,
        joinClock: NetworkJoinClock = .shared,
        companionSendDeadline: Duration = .seconds(2),
        postScanDeadline: Duration,
        unifiInventory: any UniFiNetworkServiceProtocol = UniFiNetworkService(),
        enrich: (@Sendable (ScanContext, ScanAccumulator, GatewayNameResolver) async -> Void)? = nil,
        pipelineFactory: (@MainActor (BonjourDiscoveryService, GatewayNameResolver) -> ScanPipeline)? = nil
    ) {
        self.joinClock = joinClock
        self.pipelineFactory = pipelineFactory
        self.companionSendDeadline = companionSendDeadline
        self.postScanDeadline = postScanDeadline
        self.enrich = enrich ?? { context, accumulator, nameResolver in
            await Self.identifyDevices(context: context, accumulator: accumulator, nameResolver: nameResolver, inventory: unifiInventory)
        }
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
}

// MARK: - Scan lifecycle

extension DeviceDiscoveryService {
    public func scanNetwork(subnet: String? = nil) async {
        await startScan(subnet: subnet, profile: nil)
    }

    public func scanNetwork(profile: NetworkProfile?) async {
        await startScan(subnet: nil, profile: profile)
    }

    /// Whether a scan of `profile` has nothing to scan (#777, #919). A manual or companion network is reached by route.
    /// A detected one, or none named, needs a local network, or to be a VPN's that is up and has other addresses.
    nonisolated public static func lacksNetwork(for profile: NetworkProfile?, interfaces: [NetworkUtilities.InterfaceIPv4]) -> Bool {
        guard !NetworkUtilities.hasLocalNetwork(interfaces) else { return false }
        guard let profile, profile.isLocal, profile.discoveryMethod == .auto else { return profile == nil }
        let isUp = interfaces.contains { $0.name == profile.interfaceName && profile.network.contains(ipAddress: $0.address) }
        return !isUp || profile.connectionType == .cellular || profile.network.prefixLength > 30
    }

    private func startScan(subnet: String?, profile: NetworkProfile?) async {
        guard scanAttempt == nil else { return }
        // #777: with nothing to scan, probe no guessed subnet and leave the last scan as it was.
        if (subnet ?? "").isEmpty, Self.lacksNetwork(for: profile, interfaces: localInterfaces()) {
            // An up-to-date Mac rescans and sends its list, over a VPN home too.
            if macConnectionService?.connectionState.isConnected == true {
                _ = await sendScanCommand(.scanDevices)
            }
            // Set after the wait, so a scan started during it can't change what this caller reads.
            lastScanLackedNetwork = true
            return
        }
        let attempt = ScanAttempt()
        scanAttempt = attempt
        lastScanLackedNetwork = false
        isScanning = true
        let task = Task {
            await self.performScan(subnet: subnet, profile: profile, attempt: attempt)
        }
        scanTask = task
        await task.value
        lastScanLackedNetwork = false
    }

    private func performScan(subnet: String?, profile: NetworkProfile?, attempt: ScanAttempt) async {
        defer {
            if scanAttempt === attempt {
                scanAttempt = nil
                scanTask = nil
                isScanning = false
                scanPhase = .idle
            }
        }

        guard !Task.isCancelled else { return }
        // The path the scan's device observations start on (#628).
        let token = joinClock.token(for: profile?.id)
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

        scanProgress = 0
        scanPhase = .arpScan
        discoveredDevices = staleDevices
        discoveredDevicesToken = cachedTokensByKey[cacheKey] ?? .unverified

        // Let the Mac start early, but an unresponsive link must not hold up the phone's scan.
        if macConnectionService?.connectionState.isConnected == true {
            _ = await sendScanCommand(.scanDevices)
        }
        guard !Task.isCancelled else { return }

        let bonjourService = bonjourFactory?() ?? BonjourDiscoveryService()
        if pipelineFactory == nil || bonjourFactory != nil {
            bonjourService.startDiscovery()
        }
        defer { bonjourService.stopDiscovery() }
        // The scan's Bonjour wait counts from when the browsers are up (#886).
        await bonjourService.browsersStarted()
        guard !Task.isCancelled, scanAttempt === attempt else { return }
        // The network changed meanwhile: drop the scan now, as at its end.
        guard joinClock.isCurrent(token) else {
            finishScan([], restoring: staleDevices, cacheKey: cacheKey, token: token, profile: profile, macSightings: [])
            return
        }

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
        let nameResolver = GatewayNameResolver(interface: interfaceName)

        let pipeline = pipelineFactory?(bonjourService, nameResolver)
            ?? Self.makePipeline(bonjourService: bonjourService, nameResolver: nameResolver)

        // Run the scan engine
        let engine = attempt.engine
        // The closure runs on the main actor itself: Swift 6.1 rejects sending the weak `self`
        // into `MainActor.run` from a nonisolated closure (#535).
        _ = await engine.scan(pipeline: pipeline, context: context) { @MainActor [weak self] progress, phaseID in
            await self?.publishProgress(progress, phaseID: phaseID, attempt: attempt, token: token, profileID: profileID)
        }

        guard !Task.isCancelled else { return }

        // Phase: Mac companion merge
        scanPhase = .companion
        scanProgress = 0.90

        await finishDiscovery(context: context, nameResolver: nameResolver, filter: filter, profile: profile, attempt: attempt)

        guard scanAttempt === attempt, !Task.isCancelled else { return }
        scanProgress = 0.95
        let sorted = await engine.accumulator.sortedSnapshot().map { Self.withProfile($0, profileID: profileID) }
        guard scanAttempt === attempt, !Task.isCancelled else { return }
        let result = Self.finalDevices(scanned: sorted, previous: staleDevices)
        finishScan(result, restoring: staleDevices, cacheKey: cacheKey, token: token, profile: profile, macSightings: attempt.macSightings)
    }

    private func publishProgress(_ progress: Double, phaseID: ScanPhaseID, attempt: ScanAttempt, token: JoinToken, profileID: UUID?) async {
        guard scanAttempt === attempt, !Task.isCancelled else { return }
        let shouldPublish = attempt.progressCoalescer.shouldPublish(
            progress: progress, phase: phaseID.rawValue, timestamp: ProcessInfo.processInfo.systemUptime
        )
        guard shouldPublish else { return }

        let snapshot = await attempt.engine.accumulator.snapshot()
        guard scanAttempt === attempt, !Task.isCancelled else { return }
        scanProgress = progress
        discoveredDevices = snapshot.map { Self.withProfile($0, profileID: profileID, keepCached: false) }
        discoveredDevicesToken = token
        if let phase = ScanDisplayPhase(phaseID: phaseID) {
            scanPhase = phase
        }
    }

    private func sendScanCommand(_ action: CommandAction) async -> Bool {
        await AsyncDeadline.run(for: companionSendDeadline) { @MainActor in
            guard !Task.isCancelled, let mac = self.macConnectionService else { return false }
            await mac.send(command: CommandPayload(action: action))
            return true
        } ?? false
    }

    /// A slow or suspended companion send or enrichment can outlive this wait.
    /// All of its writes belong to this scan's attempt.
    private func finishDiscovery(
        context: ScanContext, nameResolver: GatewayNameResolver, filter: ScanFilter, profile: NetworkProfile?, attempt: ScanAttempt
    ) async {
        _ = await AsyncDeadline.run(for: postScanDeadline) { @MainActor in
            guard !Task.isCancelled else { return }
            // An inventory Mac sends its list after each of its own scans (#585).
            if self.macConnectionService?.connectionState.isConnected == true,
               self.macConnectionService?.macOffersInventory != true,
               await self.sendScanCommand(.refreshDevices) {
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled else { return }
            let macConnected = self.macConnectionService?.connectionState.isConnected ?? false
            await self.mergeCompanionDevices(filter: filter, profile: profile, macConnected: macConnected, attempt: attempt)
            guard !Task.isCancelled else { return }
            await self.enrich(context, attempt.engine.accumulator, nameResolver)
        }
    }

    /// Publishes a finished scan, unless a path update or resume happened since it started (#628):
    /// then its devices may be another network's, so it is not published, cached or saved, and the
    /// list goes back to `previous`, with the token it was published under. The check and the
    /// publish run in one main-actor block.
    private func finishScan(
        _ result: [DiscoveredDevice], restoring previous: [DiscoveredDevice], cacheKey: String, token: JoinToken,
        profile: NetworkProfile?, macSightings: [DiscoveredDevice]
    ) {
        guard joinClock.isCurrent(token) else {
            Self.logger.notice("Scan dropped: the network path changed while it ran")
            discoveredDevices = previous
            discoveredDevicesToken = cachedTokensByKey[cacheKey] ?? .unverified
            droppedScanCount += 1
            onScanDropped?(profile)
            return
        }
        publishCompletedScan(result, cacheKey: cacheKey, token: token, profile: profile, macSightings: macSightings)
    }

    /// Whether the last completed scan's token is still current (#628): a caller stamps "last
    /// scanned" or counts a scan only then. False before any scan has completed, and after a
    /// scan was refused for want of a local network (#777).
    public var lastScanIsCurrent: Bool {
        !lastScanLackedNetwork && joinClock.isCurrent(completedScanToken)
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
        discoveredDevices = before.cached ?? []
        discoveredDevicesToken = before.cachedToken ?? .unverified
        beforeLastPublish = nil
        droppedScanCount += 1
        onScanDropped?(profile)
        return true
    }

    /// Publishes a scan that ran to the end. Only such a scan moves `lastScanDate` and
    /// `completedScanDevices`: a stopped one leaves a partial list (#582, #589).
    private func publishCompletedScan(
        _ result: [DiscoveredDevice], cacheKey: String, token: JoinToken, profile: NetworkProfile?, macSightings: [DiscoveredDevice]
    ) {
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
        completedScanMacSightings = macSightings
        completedScanToken = token
        discoveredDevicesToken = token
        cachedTokensByKey[cacheKey] = token
        lastScanDate = Date()
    }

    /// Identity after the Mac companion's devices are merged: the enrolled UniFi controller's
    /// list, then guesses from names, asking DNS for devices whose names don't identify them.
    /// iOS runs the hostname step here instead of in the pipeline, so a guess sees the
    /// companion's makers and names, and companion-only devices get a lookup (ADR-022).
    nonisolated private static func identifyDevices(
        context: ScanContext, accumulator: ScanAccumulator, nameResolver: GatewayNameResolver,
        inventory: any UniFiNetworkServiceProtocol
    ) async {
        await UniFiInventoryPhase(service: inventory).execute(context: context, accumulator: accumulator) { _ in }
        await HostnameIdentityPhase(lookUpName: { await nameResolver.resolve(ipAddress: $0) })
            .execute(context: context, accumulator: accumulator) { _ in }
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

    public func stopScan() {
        scanAttempt = nil
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        scanPhase = .idle
    }

    /// Called when the device has joined a different network: drops the old network's
    /// devices from the list, lets a scan of the old network wind down,
    /// then scans the new one. The old network's devices stay in its cache for next time.
    public func rescanAfterNetworkChange(profile: NetworkProfile?) async {
        networkChangeRequest &+= 1
        let request = networkChangeRequest
        while request == networkChangeRequest, let running = scanTask {
            running.cancel()
            await running.value
        }
        guard request == networkChangeRequest else { return }
        isScanning = false
        discoveredDevices = []
        scanProgress = 0
        scanPhase = .idle
        await scanNetwork(profile: profile)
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
        filter: ScanFilter, profile: NetworkProfile?, macConnected: Bool, attempt: ScanAttempt
    ) async {
        let list = macConnectionService?.lastDeviceList, receivedAt = macConnectionService?.lastDeviceListReceivedAt
        let ownLastScan = ScanHistory().lastScanTime(for: profile?.id)
        if let list, list.network != nil {
            // The phone's current network, not the scanned or selected profile (#624).
            attempt.macSightings = profile.map { scanned in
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
            into: attempt.engine.accumulator
        )
    }

    /// An inventory Mac's answers for a scan of `scanned` (#585, #624): only while its inventory is live
    /// for the network the phone is on now (`current`), and `scanned` is that network.
    nonisolated public static func inventoryMacSightings(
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
