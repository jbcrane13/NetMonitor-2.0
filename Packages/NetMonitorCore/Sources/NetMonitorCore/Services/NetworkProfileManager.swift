import Foundation
#if os(macOS)
import SystemConfiguration
#endif

@MainActor
@Observable
public final class NetworkProfileManager {
    public private(set) var profiles: [NetworkProfile] = []
    /// The last network switched to, which is the last one scanned. Scanning a manual network
    /// makes it active, so this isn't the network this device is on; that's ``localProfile``.
    public private(set) var activeProfile: NetworkProfile?

    /// The network this device is on: the auto-detected local network (#441).
    public var localProfile: NetworkProfile? {
        profiles.first { $0.isLocal && $0.discoveryMethod == .auto } ?? profiles.first(where: \.isLocal)
    }

    /// ``localProfile`` only while this device has a live interface. The saved local profile
    /// outlives a disconnect, so automatic scans use this and skip a network they can't reach.
    public var connectedLocalProfile: NetworkProfile? {
        activeProfilesProvider().isEmpty ? nil : localProfile
    }

    /// Whether an observation of network `id` still describes where this device is (#628): see
    /// `observationNetworkIsCurrent(_:saved:current:)`, with this manager's profiles.
    public func observationNetworkIsCurrent(_ id: UUID) -> Bool {
        Self.observationNetworkIsCurrent(id, saved: profiles, current: connectedLocalProfile)
    }

    private let userDefaults: UserDefaults
    private let activeProfilesProvider: @Sendable () -> [NetworkProfile]
    /// Which same-subnet network the detected local network is (#628 PR B): given its group and the
    /// ID it had before identification (the v1 map's), the ID it goes by. Set on the Mac by
    /// `NetworkIdentityController`; nil keeps the v1 ID (the iPhone).
    @ObservationIgnored public var localNetworkIdentity: (@MainActor (NetworkGroup, UUID) -> UUID)?

    nonisolated private static let storageKey = "netmonitor.networkProfiles"
    /// The saved list as this copy last read it. When it differs, another copy has saved since (#1122).
    @ObservationIgnored private var lastReadList: Data?

    public init(
        userDefaults: UserDefaults = .standard,
        activeProfilesProvider: @escaping @Sendable () -> [NetworkProfile] = NetworkProfileManager.detectActiveProfiles
    ) {
        self.userDefaults = userDefaults
        self.activeProfilesProvider = activeProfilesProvider

        loadProfiles()
        detectLocalNetwork()

        if activeProfile == nil {
            activeProfile = Self.primaryProfile(from: profiles) ?? profiles.first
        }
    }

    @discardableResult
    public func addProfile(gateway: String, subnet: String, name: String) -> NetworkProfile? {
        guard let gatewayValue = NetworkUtilities.ipv4ToUInt32(gateway),
              let cidr = Self.parseCIDR(subnet),
              gatewayValue >= cidr.networkAddress, gatewayValue <= cidr.broadcastAddress else {
            return nil
        }
        takeInOtherCopiesChanges()

        let network = NetworkUtilities.IPv4Network(
            networkAddress: cidr.networkAddress,
            broadcastAddress: cidr.broadcastAddress,
            interfaceAddress: gatewayValue,
            netmask: cidr.netmask
        )
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? "Network \(cidr.cidr)" : trimmedName

        if let existingIndex = profiles.firstIndex(where: {
            $0.gatewayIP == gateway && $0.subnet == cidr.cidr
        }) {
            var existing = profiles[existingIndex]
            // Never demote this device's auto-detected network to a manual one.
            if existing.isLocal && existing.discoveryMethod == .auto && !NetworkUtilities.isVirtualMachineBridge(existing.interfaceName) {
                return existing
            }
            existing.name = resolvedName
            existing.ipAddress = gateway
            existing.network = network
            existing.gatewayIP = gateway
            existing.subnet = cidr.cidr
            existing.isLocal = false
            existing.discoveryMethod = .manual
            if existing.interfaceName.isEmpty {
                existing.interfaceName = "manual-\(gateway)"
            }

            profiles[existingIndex] = existing
            if activeProfile?.id == existing.id {
                activeProfile = existing
            }
            persistProfiles()
            return existing
        }

        let profile = NetworkProfile(
            id: UUID(),
            interfaceName: "manual-\(gateway)",
            ipAddress: gateway,
            network: network,
            connectionType: .ethernet,
            name: resolvedName,
            gatewayIP: gateway,
            subnet: cidr.cidr,
            isLocal: false,
            discoveryMethod: .manual
        )
        profiles.append(profile)

        if activeProfile == nil {
            activeProfile = profile
        }

        persistProfiles()
        return profile
    }

    /// Adds or updates a profile discovered via companion handshake.
    @discardableResult
    public func upsertCompanionProfile(
        gateway: String,
        subnet: String,
        name: String,
        interfaceName: String? = nil
    ) -> NetworkProfile? {
        guard let gatewayValue = NetworkUtilities.ipv4ToUInt32(gateway),
              let cidr = Self.parseCIDR(subnet),
              gatewayValue >= cidr.networkAddress, gatewayValue <= cidr.broadcastAddress else {
            return nil
        }
        takeInOtherCopiesChanges()

        let normalizedInterface = interfaceName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let resolvedInterface = normalizedInterface.flatMap { $0.isEmpty ? nil : $0 } ?? "companion-\(gateway)"
        let resolvedName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Companion \(cidr.cidr)"
            : name.trimmingCharacters(in: .whitespacesAndNewlines)

        let network = NetworkUtilities.IPv4Network(
            networkAddress: cidr.networkAddress,
            broadcastAddress: cidr.broadcastAddress,
            interfaceAddress: gatewayValue,
            netmask: cidr.netmask
        )
        let connectionType = Self.inferConnectionType(for: resolvedInterface)

        // The companion is on this device's own network, or on one the user added: keep that profile as-is.
        if let known = profiles.first(where: {
            $0.discoveryMethod != .companion && $0.gatewayIP == gateway && $0.subnet == cidr.cidr
        }) {
            return known
        }

        if let existingIndex = profiles.firstIndex(where: {
            ($0.gatewayIP == gateway && $0.subnet == cidr.cidr) ||
            ($0.discoveryMethod == .companion && $0.interfaceName == resolvedInterface)
        }) {
            var existing = profiles[existingIndex]
            existing.name = resolvedName
            existing.interfaceName = resolvedInterface
            existing.ipAddress = gateway
            existing.network = network
            existing.connectionType = connectionType
            existing.gatewayIP = gateway
            existing.subnet = cidr.cidr
            existing.isLocal = false
            existing.discoveryMethod = .companion
            profiles[existingIndex] = existing

            if activeProfile?.id == existing.id {
                activeProfile = existing
            }

            persistProfiles()
            return existing
        }

        let profile = NetworkProfile(
            id: UUID(),
            interfaceName: resolvedInterface,
            ipAddress: gateway,
            network: network,
            connectionType: connectionType,
            name: resolvedName,
            gatewayIP: gateway,
            subnet: cidr.cidr,
            isLocal: false,
            discoveryMethod: .companion
        )
        profiles.append(profile)

        if activeProfile == nil {
            activeProfile = profile
        }

        persistProfiles()
        return profile
    }

    @discardableResult
    public func removeProfile(id: UUID) -> Bool {
        takeInOtherCopiesChanges()
        guard let index = profiles.firstIndex(where: { $0.id == id }) else {
            return false
        }

        let profile = profiles[index]
        guard !(profile.isLocal && profile.discoveryMethod == .auto) else {
            return false
        }

        profiles.remove(at: index)

        if activeProfile?.id == id {
            activeProfile = Self.primaryProfile(from: profiles) ?? profiles.first
        }

        persistProfiles()
        return true
    }

    @discardableResult
    public func switchProfile(id: UUID) -> Bool {
        guard let profile = profiles.first(where: { $0.id == id }) else {
            return false
        }

        activeProfile = profile
        return true
    }

    public func detectLocalNetwork() {
        guard var detected = activeProfilesProvider().first else {
            if activeProfile == nil {
                activeProfile = profiles.first
            }
            return
        }

        takeInOtherCopiesChanges()
        detected.isLocal = true
        detected.discoveryMethod = .auto
        // Each network the device joins gets its own id, so devices found on one network
        // are never listed, merged or cached under another one on the same interface.
        var networkID = resolveLocalNetworkID(for: detected)
        if let localNetworkIdentity {
            networkID = localNetworkIdentity(NetworkGroup(interface: detected.interfaceName, subnet: detected.subnet), networkID)
        }
        if networkID != detected.id {
            detected = detected.withID(networkID)
        }

        if let index = profiles.firstIndex(where: {
            $0.id == detected.id ||
            ($0.isLocal && $0.discoveryMethod == .auto) ||
            $0.interfaceName == detected.interfaceName
        }) {
            let existing = profiles[index]
            // The name is always regenerated: neither app can rename a detected network, and
            // a new subnet on the same interface must not keep the old network's name (#359).
            if existing.subnet == detected.subnet {
                detected.lastScanned = existing.lastScanned
                detected.deviceCount = existing.deviceCount
            }
            profiles[index] = detected
        } else {
            profiles.append(detected)
        }

        profiles.removeAll { profile in
            profile.id != detected.id && profile.isLocal && profile.discoveryMethod == .auto
        }

        if activeProfile?.id == detected.id || activeProfile == nil {
            activeProfile = detected
        } else if let activeID = activeProfile?.id,
                  !profiles.contains(where: { $0.id == activeID }) {
            activeProfile = detected
        }

        persistProfiles()
    }

    // MARK: - Static Interface Enumeration

    /// Returns all active IPv4 network interfaces, sorted by priority
    /// (Wi-Fi first, then Ethernet, then others).
    ///
    /// Filters out:
    /// - Loopback (lo0)
    /// - Link-local addresses (169.254.x.x)
    /// - Interfaces that are not UP and RUNNING
    /// - Duplicate interface entries
    nonisolated public static func detectActiveProfiles() -> [NetworkProfile] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var profiles: [NetworkProfile] = []
        var seen = Set<String>()

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let iface = ptr.pointee

            guard let address = iface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }

            let name = String(cString: iface.ifa_name)
            guard name != "lo0", !seen.contains(name) else { continue }

            let flags = Int32(iface.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0,
                  let network = NetworkUtilities.detectLocalIPv4Network(interface: name),
                  let ip = NetworkUtilities.detectLocalIPAddress(interface: name) else { continue }

            // Skip link-local (APIPA) addresses
            guard !ip.hasPrefix("169.254.") else { continue }

            let connectionType = detectedType(of: name)

            profiles.append(NetworkProfile(
                interfaceName: name,
                ipAddress: ip,
                network: network,
                connectionType: connectionType
            ))
            seen.insert(name)
        }

        return inPickOrder(profiles)
    }

    /// The networks this device can be on, the one to pick first: never a virtual machine's bridge (#1228).
    nonisolated static func inPickOrder(_ found: [NetworkProfile]) -> [NetworkProfile] {
        found.filter { !NetworkUtilities.isVirtualMachineBridge($0.interfaceName) }.sorted { sortPriority($0) < sortPriority($1) }
    }

    /// Returns the "primary" profile — the first active interface by priority,
    /// or nil if no interfaces are active.
    nonisolated public static func primaryProfile() -> NetworkProfile? {
        detectActiveProfiles().first
    }

    // MARK: - Helpers

    private struct CIDRDescriptor {
        let networkAddress: UInt32
        let broadcastAddress: UInt32
        let netmask: UInt32
        let cidr: String
    }

    nonisolated private static func parseCIDR(_ value: String) -> CIDRDescriptor? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/")
        guard parts.count == 2,
              let networkAddress = NetworkUtilities.ipv4ToUInt32(String(parts[0])),
              let prefixLength = Int(parts[1]),
              prefixLength >= 0,
              prefixLength <= 32 else {
            return nil
        }

        let netmask: UInt32
        if prefixLength == 0 {
            netmask = 0
        } else {
            netmask = UInt32.max << UInt32(32 - prefixLength)
        }

        let normalizedNetwork = networkAddress & netmask
        let broadcastAddress = normalizedNetwork | ~netmask
        let cidr = "\(NetworkUtilities.uint32ToIPv4(normalizedNetwork))/\(prefixLength)"

        return CIDRDescriptor(
            networkAddress: normalizedNetwork,
            broadcastAddress: broadcastAddress,
            netmask: netmask,
            cidr: cidr
        )
    }

    nonisolated private static func primaryProfile(from profiles: [NetworkProfile]) -> NetworkProfile? {
        profiles.first(where: { $0.isLocal }) ?? profiles.first
    }

    /// This device's own interface: `en0` is Wi-Fi unless macOS says it is Ethernet, as on a Mac mini (#1229).
    nonisolated static func detectedType(of interface: String, en0IsEthernet: Bool = en0IsEthernet) -> ConnectionType {
        interface == "en0" && en0IsEthernet ? .ethernet : inferConnectionType(for: interface)
    }

    #if os(macOS)
    nonisolated static let en0IsEthernet = (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []).contains {
        SCNetworkInterfaceGetBSDName($0) as String? == "en0" && SCNetworkInterfaceGetInterfaceType($0) == kSCNetworkInterfaceTypeEthernet
    }
    #else
    nonisolated static let en0IsEthernet = false
    #endif

    nonisolated private static func inferConnectionType(for interface: String) -> ConnectionType {
        switch interface {
        case "en0":
            return .wifi
        case "en1", "en2", "en3", "en4", "en5":
            return .ethernet
        default:
            if interface.hasPrefix("en") {
                return .ethernet
            }
            if interface.hasPrefix("pdp_ip") {
                return .cellular
            }
            return .ethernet
        }
    }

    /// By interface name, not by type: the order picks the network, and so the ID its devices are saved under (#1229).
    nonisolated static func sortPriority(_ profile: NetworkProfile) -> Int {
        switch inferConnectionType(for: profile.interfaceName) {
        case .wifi: return 0
        case .ethernet: return 1
        case .cellular: return 2
        case .none: return 3
        }
    }

    public func updateProfileScanInfo(
        id: UUID,
        lastScanned: Date,
        deviceCount: Int,
        gatewayReachable: Bool? = nil
    ) {
        takeInOtherCopiesChanges()
        if let index = profiles.firstIndex(where: { $0.id == id }) {
            profiles[index].lastScanned = lastScanned
            profiles[index].deviceCount = deviceCount
            if let gatewayReachable {
                profiles[index].gatewayReachable = gatewayReachable
            }
            if activeProfile?.id == id {
                activeProfile = profiles[index]
            }
            persistProfiles()
        }
    }
}

// MARK: - Persistence and per-network ids

extension NetworkProfileManager {
    // MARK: - Persistence

    /// The profiles saved in `userDefaults`, read without detecting or writing (#491). For code
    /// that only needs the current network: a manager of its own would save its startup copy of
    /// the list over networks other managers added since.
    nonisolated public static func savedProfiles(in userDefaults: UserDefaults = .standard) -> [NetworkProfile] {
        guard let data = userDefaults.data(forKey: storageKey) else { return [] }
        return (try? JSONDecoder().decode([NetworkProfile].self, from: data)) ?? []
    }

    /// The saved local network, chosen as ``localProfile`` chooses it. Read only.
    /// The network this device is on now (#582, #585): the saved local network when a live
    /// interface is on that same network (interface and subnet); nil without a live interface, or on a
    /// network not saved yet. Read only.
    nonisolated public static func currentProfile(
        active: () -> [NetworkProfile] = detectActiveProfiles, saved: () -> NetworkProfile? = { savedLocalProfile() }
    ) -> NetworkProfile? {
        guard let local = saved() else { return nil }
        return active().contains { $0.interfaceName == local.interfaceName && $0.subnet == local.subnet } ? local : nil
    }

    /// Whether an observation of network `id` still describes where this device is (#628, for
    /// `NetworkJoinClock.networkIsCurrent`): a manual or companion network (reached by route) always;
    /// the local network only while this device is on it (`current`); any other ID, such as a local
    /// network this device has left, never.
    nonisolated public static func observationNetworkIsCurrent(
        _ id: UUID, saved: [NetworkProfile], current: NetworkProfile?
    ) -> Bool {
        if let profile = saved.first(where: { $0.id == id }), !(profile.isLocal && profile.discoveryMethod == .auto) {
            return true
        }
        return current?.id == id
    }

    /// `observationNetworkIsCurrent(_:saved:current:)` with the profiles saved in `userDefaults`
    /// and the network this device is on now (`currentProfile`), for code without a manager.
    nonisolated public static func observationNetworkIsCurrent(_ id: UUID, in userDefaults: UserDefaults = .standard) -> Bool {
        observationNetworkIsCurrent(
            id, saved: savedProfiles(in: userDefaults), current: currentProfile(saved: { savedLocalProfile(in: userDefaults) })
        )
    }

    nonisolated public static func savedLocalProfile(in userDefaults: UserDefaults = .standard) -> NetworkProfile? {
        let saved = savedProfiles(in: userDefaults)
        return saved.first { $0.isLocal && $0.discoveryMethod == .auto } ?? saved.first(where: \.isLocal)
    }

    private func loadProfiles() {
        lastReadList = userDefaults.data(forKey: Self.storageKey)
        let decoded = Self.savedProfiles(in: userDefaults)
        guard !decoded.isEmpty else { return }
        profiles = decoded
        activeProfile = Self.primaryProfile(from: decoded)
    }

    /// Run before each change: saving this copy's list must not undo what another copy saved since (#1122).
    /// A missing, unreadable or empty list keeps the one in memory, and `activeProfile` stays this copy's own.
    private func takeInOtherCopiesChanges() {
        guard let data = userDefaults.data(forKey: Self.storageKey), data != lastReadList,
              let saved = try? JSONDecoder().decode([NetworkProfile].self, from: data), !saved.isEmpty else { return }
        lastReadList = data
        profiles = saved
        activeProfile = saved.first { $0.id == activeProfile?.id } ?? activeProfile
    }

    private func persistProfiles() {
        guard let encoded = try? JSONEncoder().encode(profiles) else { return }
        userDefaults.set(encoded, forKey: Self.storageKey)
        // Read back: a list given at launch (UI tests) hides the one just saved.
        lastReadList = userDefaults.data(forKey: Self.storageKey)
    }

    // MARK: - Per-network ids

    /// "interface|subnet" → profile id, for every local network this device has been on.
    nonisolated private static let knownLocalNetworksKey = "netmonitor.knownLocalNetworkIDs"

    /// The v1 map, "interface|subnet" → network ID: what identification migrates from (#628 PR B). Like
    /// `resolveLocalNetworkID`, it's seeded with the local profile saved before the map existed (#645).
    nonisolated public static func knownLocalNetworkIDs(in userDefaults: UserDefaults = .standard) -> [String: UUID] {
        var known = (userDefaults.dictionary(forKey: knownLocalNetworksKey) as? [String: String] ?? [:])
            .compactMapValues(UUID.init(uuidString:))
        for profile in savedProfiles(in: userDefaults) where profile.isLocal && profile.discoveryMethod == .auto {
            let key = localNetworkKey(interface: profile.interfaceName, subnet: profile.subnet)
            if known[key] == nil, !known.values.contains(profile.id) {
                known[key] = profile.id
            }
        }
        return known
    }

    nonisolated static func localNetworkKey(interface: String, subnet: String) -> String {
        "\(interface)|\(subnet)"
    }

    /// The id the detected network goes by. Before this, a detected network's id was its
    /// interface's `stableID`, so the home network and any other Wi-Fi shared one id and
    /// each one showed the other's devices. Now:
    /// - a network seen before keeps the id it had, so its devices come back;
    /// - the first network seen on an interface keeps the interface's `stableID`, which is
    ///   what every existing install already stored its devices under;
    /// - any other network on that interface gets an id derived from interface and subnet.
    /// Read from and written to `userDefaults` on every call, because each view model owns
    /// its own manager and they must all agree on the id.
    private func resolveLocalNetworkID(for detected: NetworkProfile) -> UUID {
        let stored = userDefaults.dictionary(forKey: Self.knownLocalNetworksKey) as? [String: String] ?? [:]
        var known = stored.compactMapValues(UUID.init(uuidString:))
        let before = known

        // Seed with the local profile persisted before this map existed, so an update keeps
        // the current network's devices under the id they were saved with.
        for profile in profiles where profile.isLocal && profile.discoveryMethod == .auto {
            let key = Self.localNetworkKey(interface: profile.interfaceName, subnet: profile.subnet)
            if known[key] == nil, !known.values.contains(profile.id) {
                known[key] = profile.id
            }
        }

        let key = Self.localNetworkKey(interface: detected.interfaceName, subnet: detected.subnet)
        let id: UUID
        if let existing = known[key] {
            id = existing
        } else if known.values.contains(detected.id) {
            id = NetworkProfile.networkID(forKey: key)
            known[key] = id
        } else {
            id = detected.id
            known[key] = id
        }

        if known != before {
            userDefaults.set(known.mapValues(\.uuidString), forKey: Self.knownLocalNetworksKey)
        }
        return id
    }
}
