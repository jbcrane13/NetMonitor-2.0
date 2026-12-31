import Foundation
import NetMonitorCore
import SwiftData
import NetworkScanKit

@MainActor
@Observable
final class DeviceDetailViewModel {
    /// The device's primary row (#594): its name, notes, type and rules. For a device of one row,
    /// that row.
    var device: LocalDevice?
    /// The device as lists show it: every member, the current one first (``members``).
    private(set) var projection: DeviceProjection?
    /// The row detail was opened on from the scan's list, whose address it may probe.
    private var openedMember: LocalDevice?
    var isLoading: Bool = false
    var error: String?
    var isScanning: Bool = false
    var isDiscovering: Bool = false
    /// What the last "wake every interface" said (#594).
    private(set) var wakeResult: String?
    /// Whether the detail shows a maker, model or type the on-device model suggested (#449).
    private(set) var isShowingSuggestion = false
    /// The type the model suggested while the device's type is unknown; written only on accept.
    private(set) var suggestedType: DeviceType?
    /// Who suggested what's shown: this phone's model or the Mac's (#586).
    private(set) var suggestionSource: InsightSource?

    private let macLookupService: any MACVendorLookupServiceProtocol
    private let nameResolver: any DeviceNameResolverProtocol
    private let portScanner: any PortScannerServiceProtocol
    private let bonjourService: any BonjourDiscoveryServiceProtocol
    let deviceDiscoveryService: any DeviceDiscoveryServiceProtocol
    let suggester: DeviceSuggester
    /// Whether a suggestion can be asked for now.
    var suggesterCanSuggest: Bool { suggester.canSuggest }
    private let wakeService: any WakeOnLANServiceProtocol
    /// Stores that name rows by ID; removing an interface re-points them to the device (#594).
    let references: [any DeviceReferenceStore]
    /// The reconciled scans, for "seen by the previous scan" in the row match (#596).
    private let scanHistory: ScanHistory
    /// "Now" for the 30-day window of grouping suggestions (#594 PR2).
    let clock: @MainActor () -> Date
    /// Where grouping actions report a device coming back online (#619); nil reports nothing.
    let dispatcher: (any DeviceEventDispatcherProtocol)?
    /// A probe's result is saved only if no path update or resume happened since it started (#628).
    private let joinClock: NetworkJoinClock
    /// How `DeviceGroupWriter` saves a grouping or interface change; tests make it fail (#725).
    let groupSave: @MainActor (ModelContext) throws -> Void
    /// Suggestions, the override confirmation and the undo toast (#594 PR2).
    let grouping = DeviceGroupingState()
    private(set) var modelContext: ModelContext?
    /// The running suggestion. Cancelled on reload and when the view model goes away, so it
    /// never writes to a row that has been replaced or deleted.
    nonisolated(unsafe) var suggestionTask: Task<Void, Never>?
    /// Waits for the Mac to be askable again after a pass that got no answer (#642 final check).
    nonisolated(unsafe) var suggestionRetryTask: Task<Void, Never>?
    /// Fingerprint of the evidence the running or last suggestion pass was started with.
    var suggestionFingerprint: String?
    /// Which address DNS, the port scan and service discovery may probe (``probeAddress``).
    private enum NameLookup {
        /// The row's own address: detail was opened on it from the scan's list.
        case savedAddress
        /// Opened by ID (#584): wherever the latest completed scan confirms a member's real MAC,
        /// checked again at every probe, since a newer scan can move the device.
        case confirmedByScan
    }

    private var nameLookup = NameLookup.savedAddress
    /// The token of the observation that says where the device is (#628): the current scan that
    /// listed it, or the completed scan that confirmed it. Probes run and save only under it.
    private var probeToken: JoinToken?
    private let maxServiceResolves = 80
    private let maxServiceResolveConcurrency = 8

    init(
        macLookupService: any MACVendorLookupServiceProtocol = MACVendorLookupService(),
        nameResolver: any DeviceNameResolverProtocol = UITestBootstrap.nameResolver ?? DeviceNameResolver(),
        portScanner: any PortScannerServiceProtocol = PortScannerService(),
        bonjourService: any BonjourDiscoveryServiceProtocol = BonjourDiscoveryService(),
        deviceDiscoveryService: any DeviceDiscoveryServiceProtocol = DeviceDetailViewModel.appDiscovery,
        suggester: DeviceSuggester = DeviceSuggester(
            service: UITestBootstrap.identityService ?? PhoneModel.identityService, store: DeviceSuggestionStore()
        ),
        wakeService: any WakeOnLANServiceProtocol = WakeOnLANService(),
        references: [any DeviceReferenceStore] = [NetworkEventService.shared],
        scanHistory: ScanHistory = ScanHistory(),
        clock: @escaping @MainActor () -> Date = Date.init,
        dispatcher: (any DeviceEventDispatcherProtocol)? = nil,
        joinClock: NetworkJoinClock = .shared,
        groupSave: @escaping @MainActor (ModelContext) throws -> Void = UITestBootstrap.groupSave
    ) {
        self.joinClock = joinClock
        self.groupSave = groupSave
        self.dispatcher = dispatcher
        self.macLookupService = macLookupService
        self.nameResolver = nameResolver
        self.portScanner = portScanner
        self.bonjourService = bonjourService
        self.deviceDiscoveryService = deviceDiscoveryService
        self.suggester = suggester
        self.wakeService = wakeService
        self.references = references
        self.scanHistory = scanHistory
        self.clock = clock
    }

    deinit {
        suggestionTask?.cancel()
        suggestionRetryTask?.cancel()
    }

    /// The ports a device-page scan probes: common service ports plus every port a device-type
    /// rule reads, such as a printer's 9100, so a described rule's target can probe one (#572).
    private let commonPorts = Set([
        21, 22, 23, 25, 53, 80, 110, 143, 443, 445, 548, 631,
        993, 995, 3306, 3389, 5432, 5900, 8080, 8443
    ]).union(DeviceTypeInferenceService.rulePorts).sorted()

    /// Loads the saved row for the device at `ipAddress` on `networkID` (the network the list
    /// showed it on), creating one if none matches.
    /// `macAddress` is the MAC the list showed, used when the live scan doesn't have the device
    /// (a cached result), so a device whose IP changed still matches its row.
    func loadDevice(ipAddress: String, networkID: UUID? = nil, macAddress: String? = nil, context: ModelContext) {
        suggestionTask?.cancel()
        suggestionTask = nil
        suggestionFingerprint = nil
        modelContext = context
        error = nil
        nameLookup = .savedAddress
        let live = Self.liveScan(deviceDiscoveryService)
        let scanned = live.first { $0.ipAddress == ipAddress && (networkID == nil || $0.networkProfileID == networkID) }
        let network = networkID ?? scanned?.networkProfileID
        // Only a device that answered the current scan, under a token still current, makes, moves or
        // fills a row (#628). Otherwise (a stale or unstamped list, one from disk, another network's
        // cache, or a cached entry: listed but silent this scan, at an old address) the saved row the
        // entry names opens read-only, and nothing is probed. Checked here, in the block that writes.
        let listToken = deviceDiscoveryService.discoveredDevicesToken
        guard scanned?.isCached == false, Self.observationIsCurrent(listToken, on: joinClock) else {
            probeToken = nil
            let row = Self.existingRow(ipAddress: ipAddress, macAddress: macAddress, networkID: network, in: context)
            openedMember = row
            showDevice(of: row)
            // #720: only a device that answered a scan the network has since left is "the network
            // changed"; one missing from the live list (cold launch's disk cache) or cached is not.
            error = row != nil ? nil : (scanned?.isCached == false ? Self.interruptedScanMessage : Self.notInLatestScanMessage)
            return
        }
        probeToken = listToken
        let row = Self.savedRow(
            ipAddress: ipAddress,
            scanned: scanned,
            macAddress: scanned?.macAddress ?? macAddress,
            networkID: network,
            scan: live.filter { $0.networkProfileID == network },
            scanTime: deviceDiscoveryService.lastScanDate ?? Date(),
            previousScan: deviceDiscoveryService.lastScanDate.flatMap { scanHistory.previousReconciled(beforeScan: $0, for: network) },
            in: context
        )
        openedMember = row
        // The row is one interface; detail shows its device (#594).
        showDevice(of: row)
        // The scan knows more than a fresh row: merge its maker, model and friendly name by
        // rank (ADR-022), and fill the MAC-prefix maker, MAC and hostname where the row has
        // none (#426), into the interface the scan saw. The header shows `maker`.
        defer { startSuggestion() }
        guard let scanned else {
            return
        }
        Self.adopt(scanned, into: row)
    }

    /// Merges what a scan knows into a saved row, as detail does when it opens: maker, model and
    /// friendly name by rank (ADR-022), and the MAC-prefix maker, MAC and hostname where the row
    /// has none (#426). Described rules save rows the same way (#571).
    static func adopt(_ scanned: DiscoveredDevice, into device: LocalDevice) {
        device.mergeIdentity(scanned.identity)
        if device.vendor?.isEmpty ?? true, let vendor = scanned.vendor, !vendor.isEmpty {
            device.vendor = vendor
        }
        if device.macAddress.isEmpty, let mac = scanned.macAddress, !mac.isEmpty {
            device.macAddress = mac
        }
        if device.hostname?.isEmpty ?? true, let name = scanned.hostname, !name.isEmpty {
            device.hostname = name
        }
    }

    /// The discovery the app's lists come from: the UI-test fixture's under `UITEST_FAKE_DEVICES`.
    static var appDiscovery: any DeviceDiscoveryServiceProtocol {
        UITestFakeDeviceFeed.isEnabled ? UITestFakeDiscoveryService.shared : DeviceDiscoveryService.shared
    }

    /// The latest scan, as device detail matches rows against it. Under the UI-test fixture
    /// the dashboard lists fake devices; detail sees them too. The label sheet's duplicate-MAC
    /// check uses the same list (#456). A row write from it first checks the token it was observed
    /// under (`discoveredDevicesToken`, #628).
    static func liveScan(_ service: any DeviceDiscoveryServiceProtocol = DeviceDetailViewModel.appDiscovery) -> [DiscoveredDevice] {
        // Under the fixture, the dashboard lists the feed's devices as the current scan (#628).
        service.discoveredDevices + (UITestFakeDeviceFeed.isEnabled ? UITestFakeDeviceFeed().devices : [])
    }

    // MARK: - Identity suggestion (#449)

    func acceptSuggestion() {
        guard let device else {
            return
        }
        change(device) { suggester.accept(device) }
        refreshSuggestionState()
    }

    func dismissSuggestion() {
        guard let device else {
            return
        }
        if device.identity.withoutSuggestions == device.identity {
            suggester.dismiss(device) // Only a suggested type, which isn't on the row: nothing to read or save.
        } else {
            change(device) { suggester.dismiss(device) }
        }
        refreshSuggestionState()
    }

    func refreshSuggestionState() {
        guard let device else {
            isShowingSuggestion = false
            suggestedType = nil
            suggestionSource = nil
            return
        }
        isShowingSuggestion = suggester.isShowingSuggestion(device)
        suggestedType = suggester.suggestedType(for: device)
        suggestionSource = suggester.suggestionSource(for: device)
    }

    func saveContext() {
        try? modelContext?.save()
    }

    /// Enrich device data with the MAC-prefix maker and resolved hostname, on the probed member
    /// (else the current one): both describe one interface.
    func enrichDevice(bonjourServices _: [BonjourService]) async {
        // Values and the row's ID across the awaits; the row is fetched by ID and saved only under
        // the observation's token (#628).
        guard let device = probedMember?.row ?? current, let token = probeToken else { return }
        let rowID = device.id
        let needsVendor = device.vendor?.isEmpty ?? true
        let needsHostname = device.resolvedHostname == nil
        isLoading = true
        defer { isLoading = false }

        // Extract Sendable values before async work
        let macAddress = device.macAddress
        let ipAddress = probedMember.flatMap { $0.row === device ? $0.address : nil }

        // Look up the MAC-prefix maker (`vendor`, ADR-022); skip without a MAC
        if needsVendor, !macAddress.isEmpty {
            let vendor: String? = await withTaskGroup(of: String?.self) { group in
                group.addTask {
                    await self.macLookupService.lookup(macAddress: macAddress)
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(5))
                    return nil
                }
                let result = await group.next()
                group.cancelAll()
                return result.flatMap { $0 }
            }
            if !Task.isCancelled, let row = rowToUpdate(rowID, startedWith: token) {
                row.vendor = vendor
            }
        }

        guard !Task.isCancelled else { return }

        // Resolve hostname with timeout to prevent hanging on DNS
        if needsHostname, let ipAddress {
            let hostname: String? = await withTaskGroup(of: String?.self) { group in
                group.addTask {
                    await self.nameResolver.resolve(ipAddress: ipAddress)
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(5))
                    return nil
                }
                let result = await group.next()
                group.cancelAll()
                return result.flatMap { $0 }
            }
            // Only if the device is still at that address after the wait.
            if !Task.isCancelled, probeAddress == ipAddress, let row = rowToUpdate(rowID, startedWith: token) {
                row.resolvedHostname = hostname
            }
        }
        guard !Task.isCancelled else { return }
        startSuggestion()
    }

    /// Discover Bonjour services at ``probeAddress``; they are saved on the member probed.
    func discoverServices() async {
        guard !isDiscovering, let (device, deviceIP) = probedMember, let token = probeToken else { return }
        let rowID = device.id
        isDiscovering = true
        defer { isDiscovering = false }

        // Phase 1: Collect services from stream (up to 10 seconds)
        var collectedServices: [BonjourService] = []
        let stream = bonjourService.discoveryStream(serviceType: nil)
        // A browse that never came up found out nothing: the saved services stay (#886).
        guard await bonjourService.browsersStarted(), !Task.isCancelled else {
            bonjourService.stopDiscovery()
            return
        }

        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(10))
            bonjourService.stopDiscovery()
        }

        for await service in stream {
            collectedServices.append(service)
        }
        timeoutTask.cancel()
        // A waiting or failed browse (Local Network refused) may have missed some: save nothing (#897).
        guard bonjourService.isBrowseUsable else { return }

        // Phase 2: Resolve and match services (bounded concurrency)
        var discoveredServiceNames: [String] = []
        let servicesToResolve = Array(uniqueServices(from: collectedServices).prefix(maxServiceResolves))

        await withTaskGroup(of: String?.self) { group in
            var pending = 0
            var iterator = servicesToResolve.makeIterator()

            while pending < maxServiceResolveConcurrency, let service = iterator.next() {
                pending += 1
                group.addTask { [deviceIP] in
                    guard let resolved = await self.bonjourService.resolveService(service),
                          await Self.serviceMatchesDeviceIP(resolved, deviceIP: deviceIP) else {
                        return nil
                    }
                    return "\(service.name) (\(service.type))"
                }
            }

            while pending > 0 {
                guard let name = await group.next() else { break }
                pending -= 1

                if let name, !discoveredServiceNames.contains(name) {
                    discoveredServiceNames.append(name)
                }

                if let nextService = iterator.next() {
                    pending += 1
                    group.addTask { [deviceIP] in
                        guard let resolved = await self.bonjourService.resolveService(nextService),
                              await Self.serviceMatchesDeviceIP(resolved, deviceIP: deviceIP) else {
                            return nil
                        }
                        return "\(nextService.name) (\(nextService.type))"
                    }
                }
            }
        }

        // Only on the member still probed there, fetched by ID while the probe's token is current (#628).
        guard probeAddress == deviceIP, probedMember?.row.id == rowID, let row = rowToUpdate(rowID, startedWith: token) else { return }
        row.discoveredServices = discoveredServiceNames
        startSuggestion()
    }

    private func uniqueServices(from services: [BonjourService]) -> [BonjourService] {
        var seen: Set<String> = []
        var unique: [BonjourService] = []
        unique.reserveCapacity(services.count)

        for service in services {
            let key = "\(service.name)|\(service.type)|\(service.domain)"
            if seen.insert(key).inserted {
                unique.append(service)
            }
        }
        return unique
    }

    nonisolated private static func serviceMatchesDeviceIP(_ resolved: BonjourService, deviceIP: String) async -> Bool {
        var candidates: Set<String> = []

        for address in resolved.addresses where isIPv4Address(address) {
            candidates.insert(address)
        }

        if let hostName = resolved.hostName {
            let normalizedHost = normalizeHostName(hostName)
            if isIPv4Address(normalizedHost) {
                candidates.insert(normalizedHost)
            } else if !normalizedHost.isEmpty {
                let resolvedIPs = await resolveIPv4Addresses(for: normalizedHost)
                for ip in resolvedIPs {
                    candidates.insert(ip)
                }
            }
        }

        return candidates.contains(deviceIP)
    }

    nonisolated private static func normalizeHostName(_ host: String) -> String {
        host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
    }

    nonisolated private static func isIPv4Address(_ value: String) -> Bool {
        ServiceUtilities.isIPv4Address(value)
    }

    nonisolated private static func resolveIPv4Addresses(for host: String) async -> [String] {
        await withCheckedContinuation { continuation in
            let cfHost = CFHostCreateWithName(nil, host as CFString).takeRetainedValue()
            var streamError = CFStreamError()

            guard CFHostStartInfoResolution(cfHost, .addresses, &streamError),
                  let addresses = CFHostGetAddressing(cfHost, nil)?.takeUnretainedValue() as? [Data] else {
                continuation.resume(returning: [])
                return
            }

            var resolved: Set<String> = []
            resolved.reserveCapacity(addresses.count)

            for addressData in addresses {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                addressData.withUnsafeBytes { ptr in
                    guard let sockaddr = ptr.bindMemory(to: sockaddr.self).baseAddress else { return }
                    getnameinfo(
                        sockaddr,
                        socklen_t(addressData.count),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                }

                let length = strnlen(hostname, hostname.count)
                let bytes = hostname.prefix(length).map { UInt8(bitPattern: $0) }
                guard let ip = String(bytes: bytes, encoding: .utf8) else { continue }

                if isIPv4Address(ip) {
                    resolved.insert(ip)
                }
            }

            continuation.resume(returning: Array(resolved))
        }
    }
}

// MARK: - Opening by ID (#584)

extension DeviceDetailViewModel {
    /// Loads the saved device `id` names, for links that carry `LocalDevice.id` (Ask citations,
    /// rule targets, Timeline events; #584) or a device's own ID from a list (a group's, #594).
    /// Never matches by IP: when DHCP gave the device's address to another device, the link still
    /// opens this one. The latest scan's identity is merged into a member only from the one device
    /// that answered the latest scan with that member's real MAC, and DNS is asked for a name only
    /// at the address that device answered from. A row that no longer exists loads nothing.
    func loadDevice(id: UUID, context: ModelContext) {
        suggestionTask?.cancel()
        suggestionTask = nil
        suggestionFingerprint = nil
        modelContext = context
        error = nil
        openedMember = nil
        showDevice(of: Self.row(named: id, in: context))
        // No address is probed unless the latest completed scan confirms the device is there:
        // DHCP may have given the saved address to another device.
        nameLookup = .confirmedByScan
        defer { startSuggestion() }
        // The latest completed scan fills a member, and says where to probe, only while its token is
        // current (#628).
        let scanToken = deviceDiscoveryService.completedScanToken
        guard Self.observationIsCurrent(scanToken, on: joinClock) else {
            probeToken = nil
            return
        }
        probeToken = scanToken
        for member in members {
            if let scanned = confirmedSighting(of: member) {
                Self.adopt(scanned, into: member)
            }
        }
    }

    /// The row with `id`, else a member of the group with that ID.
    static func row(named id: UUID, in context: ModelContext) -> LocalDevice? {
        var byRow = FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == id })
        byRow.fetchLimit = 1
        if let row = (try? context.fetch(byRow))?.first {
            return row
        }
        let group: UUID? = id
        var byGroup = FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.deviceGroupID == group })
        byGroup.fetchLimit = 1
        return (try? context.fetch(byGroup))?.first
    }

    /// The address DNS, the port scan and service discovery may probe for the loaded device, and
    /// write what they find onto that member's row: where it was opened from the list, or, opened
    /// by ID, where the latest scan confirmed a member's real MAC (the current member first). Nil
    /// when that can't be established (DHCP may have given the saved address to another device);
    /// the views disable those actions then.
    var probeAddress: String? {
        probedMember?.address
    }

    /// The member ``probeAddress`` belongs to; probes write to its row (#594: ports and services
    /// stay on the interface they were measured on).
    var probedMember: (row: LocalDevice, address: String)? {
        // Only while the observation that placed the device there is current (#628).
        guard device != nil, Self.observationIsCurrent(probeToken, on: joinClock) else { return nil }
        switch nameLookup {
        case .savedAddress:
            guard let row = openedMember ?? current else { return nil }
            return (row, row.ipAddress)
        case .confirmedByScan:
            for member in members {
                if let sighting = confirmedSighting(of: member) {
                    return (member, sighting.ipAddress)
                }
            }
            return nil
        }
    }

    /// The one device that answered the latest completed scan (`completedScanDevices`, never a
    /// running or stopped scan's progress list, which hides which entries only the ARP cache lists),
    /// on the row's network, with the row's real MAC. None while a scan runs, for a placeholder
    /// MAC, or for a cached sighting.
    private func confirmedSighting(of device: LocalDevice) -> DiscoveredDevice? {
        guard !deviceDiscoveryService.isScanning, let mac = DeviceMatcher.normalizedMAC(device.macAddress) else { return nil }
        let completed = deviceDiscoveryService.completedScanDevices
            + (UITestFakeDeviceFeed.isIdentityFixture ? UITestFakeDeviceFeed().devices : [])
        let confirmed = completed.filter { scanned in
            !scanned.isCached && scanned.networkProfileID == device.networkProfileID
                && DeviceMatcher.normalizedMAC(scanned.macAddress) == mac
        }
        return confirmed.count == 1 ? confirmed[0] : nil
    }

    /// Scan common ports on the device, at ``probeAddress``.
    func scanPorts() async {
        guard let (device, address) = probedMember, let token = probeToken else { return }
        let rowID = device.id
        isScanning = true
        defer { isScanning = false }

        var openPorts: [Int] = []

        for await result in await portScanner.scan(host: address, ports: commonPorts, timeout: 1.5) where result.state == .open {
            openPorts.append(result.port)
        }

        // A newer scan may have moved the device meanwhile: those ports are another device's.
        guard probeAddress == address, probedMember?.row.id == rowID, let row = rowToUpdate(rowID, startedWith: token) else { return }
        row.openPorts = openPorts.sorted()
        startSuggestion()
    }
}

// MARK: - Discovery retry

extension DeviceDetailViewModel {
    var canScanAgain: Bool {
        error == Self.interruptedScanMessage || error == Self.notInLatestScanMessage
    }

    var isDiscoveryScanning: Bool { deviceDiscoveryService.isScanning }

    func scanAgain() async -> Bool {
        guard canScanAgain, !isDiscoveryScanning else { return false }
        // A fresh discovery uses the current network, independent of the address on this page.
        let dropped = deviceDiscoveryService.droppedScanCount
        let previousScan = deviceDiscoveryService.lastScanDate
        await deviceDiscoveryService.scanNetwork(profile: CurrentNetwork.detected())
        guard let completedScan = deviceDiscoveryService.lastScanDate, completedScan != previousScan else { return false }
        return !Task.isCancelled && !deviceDiscoveryService.lastScanLackedNetwork
            && deviceDiscoveryService.droppedScanCount == dropped && deviceDiscoveryService.lastScanIsCurrent
    }
}

// MARK: - Saved row

extension DeviceDetailViewModel {
    /// The row for a device, found by the device match (#461: MAC, else IP, with private-MAC
    /// rotation) among the rows of the device's network (#463), so two networks that use the
    /// same addresses keep separate rows. `scan` is every device the latest scan saw on that
    /// network; the match needs them all so it never hands one device's row to another, such
    /// as a newcomer at the old address of a device that moved. `scanTime` is when that scan
    /// finished: the match judges "seen within grace" against it, and `previousScan` (when the scan
    /// before it was reconciled, from `ScanHistory`) counts a row it saw as recent. A row saved before rows had a
    /// network (every detail row before #463) is adopted by the first network it's opened on.
    static func savedRow(
        ipAddress: String,
        scanned: DiscoveredDevice?,
        macAddress: String? = nil,
        networkID: UUID?,
        scan: [DiscoveredDevice],
        scanTime: Date = Date(),
        previousScan: Date? = nil,
        in context: ModelContext
    ) -> LocalDevice {
        let rows = ((try? context.fetch(FetchDescriptor<LocalDevice>())) ?? []).sorted { $0.lastSeen > $1.lastSeen }
        let observation = DeviceMatchCandidate(ipAddress: ipAddress, macAddress: macAddress ?? scanned?.macAddress, name: scanned?.matchName)
        // The scan as the reconciler sees it: one observation per real MAC, at the address it
        // answered from, so a cached old address opens the same row and doesn't move it back.
        let canonical = PresenceMatch.onePerMAC(scan, known: rows.filter { $0.networkProfileID == networkID })
        var observed = canonical.map { DeviceMatchCandidate(ipAddress: $0.ipAddress, macAddress: $0.macAddress, name: $0.matchName) }
        var address = ipAddress
        let position: Int
        if let mac = DeviceMatcher.normalizedMAC(observation.macAddress),
           let index = canonical.firstIndex(where: { DeviceMatcher.normalizedMAC($0.macAddress) == mac }) {
            position = index
            address = canonical[index].ipAddress
        } else if let index = observed.firstIndex(of: observation) {
            position = index
        } else {
            observed.append(observation)
            position = observed.count - 1
        }
        var pools = [rows.filter { $0.networkProfileID == networkID }]
        if networkID != nil {
            pools.append(rows.filter { $0.networkProfileID == nil })
        }
        for (poolIndex, pool) in pools.enumerated() {
            // The rule scans save rows by (#582, `PresenceMatch`): the other devices in the scan
            // claim their own rows first, and an address alone never opens a row whose name differs.
            let known = pool.map {
                PresenceMatch.Known(DeviceMatchCandidate(ipAddress: $0.ipAddress, macAddress: $0.macAddress, name: $0.matchName),
                    lastSeen: $0.lastSeen)
            }
            // "Seen within grace" is judged at the scan's time, as the reconciler judged it, not
            // when detail opens.
            // The previous scan is the network's; rows saved without a network (the second pool)
            // judge recency by the grace window only, as the reconciler's held-for-detail check does.
            let isNetworksOwnPool = networkID != nil && poolIndex == 0
            let assignment = PresenceMatch.assign(
                known: known, observed: observed, now: scanTime, window: DeviceGracePolicy().interval,
                previousScan: isNetworksOwnPool ? previousScan : nil
            )
            guard let index = assignment[position] else { continue }
            let row = pool[index]
            if let mac = DeviceMatcher.normalizedMAC(observation.macAddress), DeviceMatcher.normalizedMAC(row.macAddress) != mac {
                row.macAddress = mac
            }
            row.ipAddress = address
            row.networkProfileID = networkID
            return row
        }
        let row = LocalDevice(ipAddress: ipAddress, macAddress: macAddress ?? scanned?.macAddress ?? "", networkProfileID: networkID)
        context.insert(row)
        return row
    }
}

// MARK: - Showing and changing a device's interfaces (#594)

extension DeviceDetailViewModel {
    /// Shows the device `row` is an interface of: its primary as ``device``, and every member,
    /// fetched in this context (`DeviceGroups.device(of:in:)`).
    func showDevice(of row: LocalDevice?) {
        guard let row else {
            device = nil
            projection = nil
            refreshGroupSuggestions()
            return
        }
        let shown = modelContext.flatMap { try? DeviceGroups.device(of: row, in: $0) } ?? DeviceGroups.project([row]).first
        projection = shown
        device = shown?.primary ?? row
        refreshGroupSuggestions()
    }

    /// "Remove this interface": deletes the member's row through `DeviceGroupWriter`, which works in
    /// its own context and re-points the row's references (Timeline entries) to the device. The
    /// device stays open on the members that remain, read again from the store (a group left with
    /// one becomes that row). Edits waiting here are saved first, so the writer sees them.
    func removeInterface(_ member: LocalDevice) {
        guard let modelContext, let projection, projection.isGroup,
              let survivor = projection.members.first(where: { $0.id != member.id })?.id
        else { return }
        prepareForLeaving(member)
        do {
            try DeviceGroupWriter(context: modelContext, references: references, save: groupSave).removeInterface(member.id)
        } catch {
            self.error = "The interface couldn't be removed. Try again."
            return
        }
        showDevice(of: Self.row(named: survivor, in: modelContext))
        startSuggestion()
    }

    /// Before `member` leaves the device shown (removed, or separated as "Not the same device"):
    /// stops the running suggestion and saves edits waiting here, so the writer sees them. When
    /// detail was opened on that member, its address now belongs to another device, so probes go
    /// only where the latest scan confirms a member from now on.
    func prepareForLeaving(_ member: LocalDevice) {
        suggestionTask?.cancel()
        saveContext()
        if openedMember === member {
            openedMember = nil
            nameLookup = .confirmedByScan
        }
    }

    /// Wake on LAN to every member's real MAC (#594): any interface may be the one that wakes it.
    /// Returns how many packets were sent.
    @discardableResult
    func wakeAllInterfaces() async -> Int {
        guard let projection else { return 0 }
        var sent = 0
        for mac in projection.realMACs where await wakeService.wake(macAddress: mac, broadcastAddress: "255.255.255.255", port: 9) {
            sent += 1
        }
        wakeResult = sent == projection.realMACs.count
            ? "Wake packet sent to \(sent) \(sent == 1 ? "interface" : "interfaces")"
            : "Wake packet sent to \(sent) of \(projection.realMACs.count) interfaces"
        return sent
    }
}

// MARK: - Observation tokens (#628)

extension DeviceDetailViewModel {
    /// A failed grouping or interface change, shown as an alert while a device is open (#725).
    /// Why a device couldn't open isn't one: the not-found screen shows that.
    var actionError: String? {
        device == nil ? nil : error
    }

    /// The alert was dismissed: the message is gone, so it can't show again later.
    func dismissActionError() {
        error = nil
    }

    /// Shown when the tapped device has no saved row and the scan that listed it is no longer current (#628).
    static let interruptedScanMessage = "From an earlier scan: the network changed since then. Scan again for this device's details."
    /// Shown when the tapped device has no saved row and is cached, or no scan has run since launch (#720).
    static let notInLatestScanMessage = "From an earlier scan: this device hasn't answered a new one yet. Scan again for its details."

    /// The row a probe started on, to save its result (#628): only while the probe's token is
    /// current, checked in the block that writes; fetched by ID from the context, else from the
    /// rows detail shows.
    func rowToUpdate(_ id: UUID, startedWith token: JoinToken) -> LocalDevice? {
        guard joinClock.isCurrent(token) else { return nil }
        if let modelContext {
            var descriptor = FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 1
            // Unreadable: a write to the row detail shows would end the app (#1020).
            guard let found = try? modelContext.fetch(descriptor) else { return nil }
            if let row = found.first {
                return row
            }
        }
        return (members + [device].compactMap { $0 }).first { $0.id == id }
    }

    /// Whether results observed under `token` may still be written to device rows (#628): only
    /// while the token is current. No token fails closed.
    static func observationIsCurrent(_ token: JoinToken?, on clock: NetworkJoinClock) -> Bool {
        clock.isCurrent(token)
    }

    /// The saved row on `networkID` with `macAddress`'s real MAC, else at `ipAddress`, else (#720) a
    /// row saved before rows had a network with that real MAC, as `savedRow`'s second pool and the
    /// Devices list read them; never one of those by address alone, and only when exactly one has
    /// that MAC (two are two saved records, and which is meant is unknown). Read only.
    static func existingRow(ipAddress: String, macAddress: String?, networkID: UUID?, in context: ModelContext) -> LocalDevice? {
        let all = (try? context.fetch(FetchDescriptor<LocalDevice>())) ?? []
        let rows = all.filter { $0.networkProfileID == networkID }
        let mac = DeviceMatcher.normalizedMAC(macAddress)
        if let mac, let row = rows.first(where: { DeviceMatcher.normalizedMAC($0.macAddress) == mac }) {
            return row
        }
        if let row = rows.first(where: { $0.ipAddress == ipAddress }) {
            return row
        }
        guard networkID != nil, let mac else { return nil }
        let unassigned = all.filter { $0.networkProfileID == nil && DeviceMatcher.normalizedMAC($0.macAddress) == mac }
        return unassigned.count == 1 ? unassigned.first : nil
    }
}
