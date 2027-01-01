import Foundation
import Testing
@testable import NetMonitorCore

/// Extended tests for NetworkProfileManager.
/// Does NOT duplicate the tests in NetworkProfileManagerTests.swift.
struct NetworkProfileManagerExtendedTests {

    // MARK: - Helpers (mirrors the pattern in NetworkProfileManagerTests)

    @MainActor
    private func makeManager(
        defaults: UserDefaults,
        localProfile: NetworkProfile? = nil
    ) -> NetworkProfileManager {
        let provider: @Sendable () -> [NetworkProfile] = {
            if let p = localProfile {
                return [p]
            }
            return []
        }
        return NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: provider)
    }

    private func makeUserDefaults() -> (UserDefaults, String) {
        let suite = "NetworkProfileManagerExtendedTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func clear(_ defaults: UserDefaults, suiteName: String) {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeLocalProfile(subnet: String = "192.168.1.0/24", ip: String = "192.168.1.10") -> NetworkProfile {
        let parts = subnet.split(separator: "/")
        let baseIP = String(parts[0])
        let prefix = Int(parts[1]) ?? 24
        let rawAddress = NetworkUtilities.ipv4ToUInt32(baseIP) ?? 0
        let netmask: UInt32 = prefix == 0 ? 0 : UInt32.max << UInt32(32 - prefix)
        let networkAddress = rawAddress & netmask
        let broadcastAddress = networkAddress | ~netmask
        let interfaceAddress = networkAddress &+ 2
        let network = NetworkUtilities.IPv4Network(
            networkAddress: networkAddress,
            broadcastAddress: broadcastAddress,
            interfaceAddress: interfaceAddress,
            netmask: netmask
        )
        return NetworkProfile(
            id: NetworkProfile.stableID(for: "en0"),
            interfaceName: "en0",
            ipAddress: ip,
            network: network,
            connectionType: .wifi,
            name: "WiFi - \(subnet)",
            gatewayIP: NetworkUtilities.uint32ToIPv4(networkAddress &+ 1),
            subnet: subnet,
            isLocal: true,
            discoveryMethod: .auto
        )
    }

    // MARK: - Tests

    @Test("addProfile: returned profile has correct gateway and subnet fields")
    @MainActor
    func addProfileFieldsAreCorrect() {
        let (defaults, suite) = makeUserDefaults()
        defer { clear(defaults, suiteName: suite) }

        let manager = makeManager(defaults: defaults)
        let profile = manager.addProfile(gateway: "10.0.0.1", subnet: "10.0.0.0/24", name: "Office")

        #expect(profile != nil)
        #expect(profile?.gatewayIP == "10.0.0.1")
        #expect(profile?.subnet == "10.0.0.0/24")
        #expect(profile?.name == "Office")
        #expect(profile?.discoveryMethod == .manual)
        #expect(profile?.isLocal == false)
    }

    @Test("addProfile: profile is added to profiles array")
    @MainActor
    func addProfileAppendsToArray() {
        let (defaults, suite) = makeUserDefaults()
        defer { clear(defaults, suiteName: suite) }

        let manager = makeManager(defaults: defaults)
        let beforeCount = manager.profiles.count
        let added = manager.addProfile(gateway: "172.16.0.1", subnet: "172.16.0.0/24", name: "VPN")

        #expect(added != nil)
        #expect(manager.profiles.count == beforeCount + 1)
        #expect(manager.profiles.contains(where: { $0.id == added!.id }))
    }

    @Test("removeProfile: removes profile by ID and returns true")
    @MainActor
    func removeProfileByID() {
        let (defaults, suite) = makeUserDefaults()
        defer { clear(defaults, suiteName: suite) }

        let manager = makeManager(defaults: defaults)
        let added = manager.addProfile(gateway: "10.5.0.1", subnet: "10.5.0.0/24", name: "Temp")
        guard let added else {
            Issue.record("addProfile returned nil")
            return
        }

        let removed = manager.removeProfile(id: added.id)
        #expect(removed == true)
        #expect(!manager.profiles.contains(where: { $0.id == added.id }))
    }

    @Test("removeProfile: returns false for unknown ID")
    @MainActor
    func removeProfileUnknownIDReturnsFalse() {
        let (defaults, suite) = makeUserDefaults()
        defer { clear(defaults, suiteName: suite) }

        let manager = makeManager(defaults: defaults)
        let result = manager.removeProfile(id: UUID())
        #expect(result == false)
    }

    @Test("Duplicate gateway detection: adding same gateway+subnet updates existing profile")
    @MainActor
    func duplicateGatewayUpdatesExisting() {
        let (defaults, suite) = makeUserDefaults()
        defer { clear(defaults, suiteName: suite) }

        let manager = makeManager(defaults: defaults)
        let first = manager.addProfile(gateway: "10.10.0.1", subnet: "10.10.0.0/24", name: "First")
        let second = manager.addProfile(gateway: "10.10.0.1", subnet: "10.10.0.0/24", name: "Updated")

        #expect(first?.id == second?.id)
        // Only one profile with this gateway should exist
        let matching = manager.profiles.filter { $0.gatewayIP == "10.10.0.1" && $0.subnet == "10.10.0.0/24" }
        #expect(matching.count == 1)
        #expect(matching.first?.name == "Updated")
    }

    @Test("UserDefaults persistence round-trip: profiles survive manager re-creation")
    @MainActor
    func userDefaultsPersistenceRoundTrip() {
        let (defaults, suite) = makeUserDefaults()
        defer { clear(defaults, suiteName: suite) }

        let localProfile = makeLocalProfile()

        let managerA = makeManager(defaults: defaults, localProfile: localProfile)
        managerA.addProfile(gateway: "192.168.99.1", subnet: "192.168.99.0/24", name: "PersistTest")

        // Re-create with fresh manager instance against same UserDefaults
        let managerB = makeManager(defaults: defaults, localProfile: localProfile)
        let found = managerB.profiles.first(where: { $0.gatewayIP == "192.168.99.1" })
        #expect(found != nil)
        #expect(found?.name == "PersistTest")
    }

    @Test("connectedLocalProfile is nil after a disconnect, though the saved local profile is kept (#485)")
    @MainActor
    func connectedLocalProfileNeedsLiveInterface() {
        let (defaults, suite) = makeUserDefaults()
        defer { clear(defaults, suiteName: suite) }

        let connected = makeManager(defaults: defaults, localProfile: makeLocalProfile())
        #expect(connected.connectedLocalProfile?.id == connected.localProfile?.id)

        let disconnected = makeManager(defaults: defaults)
        #expect(disconnected.localProfile != nil)
        #expect(disconnected.connectedLocalProfile == nil)
    }

    @Test("Empty name falls back to network CIDR label")
    @MainActor
    func emptyNameFallsBackToCIDR() {
        let (defaults, suite) = makeUserDefaults()
        defer { clear(defaults, suiteName: suite) }

        let manager = makeManager(defaults: defaults)
        let profile = manager.addProfile(gateway: "10.20.0.1", subnet: "10.20.0.0/24", name: "   ")

        #expect(profile != nil)
        // Resolved name should contain the CIDR, not be blank
        #expect(profile?.name.isEmpty == false)
        #expect(profile?.name.contains("10.20.0.0/24") == true)
    }
}

// MARK: - localProfile (#441)

@MainActor
extension NetworkProfileManagerExtendedTests {
    @Test("Scanning a manual network makes it active, but localProfile stays the local network")
    func localProfileIgnoresTheLastScannedNetwork() throws {
        let (defaults, suite) = makeUserDefaults()
        defer { clear(defaults, suiteName: suite) }
        let local = makeLocalProfile()
        let manager = makeManager(defaults: defaults, localProfile: local)
        let manual = try #require(manager.addProfile(gateway: "10.20.0.1", subnet: "10.20.0.0/24", name: "Office"))

        #expect(manager.switchProfile(id: manual.id))

        #expect(manager.activeProfile?.id == manual.id)
        #expect(manager.localProfile?.id == local.id)
        #expect(manager.localProfile?.gatewayIP == "192.168.1.1")
    }

    @Test("No local network means no localProfile, whatever is active")
    func noLocalProfileWithoutALocalNetwork() throws {
        let (defaults, suite) = makeUserDefaults()
        defer { clear(defaults, suiteName: suite) }
        let manager = makeManager(defaults: defaults)
        let manual = try #require(manager.addProfile(gateway: "10.20.0.1", subnet: "10.20.0.0/24", name: "Office"))
        manager.switchProfile(id: manual.id)
        #expect(manager.localProfile == nil)
    }

    /// The bridge can be listed first: a USB adapter plugged in after the virtual machine started.
    @Test("A virtual machine's bridge is never picked, and the others keep their order (#1228)", arguments: [
        (["bridge100"], []), (["bridge100", "en7"], ["en7"]), (["bridge101", "utun4", "bridge0", "en0"], ["en0", "utun4", "bridge0"])
    ])
    func aVirtualMachinesBridgeIsNeverPicked(up: [String], expected: [String]) {
        let network = NetworkUtilities.IPv4Network(
            networkAddress: 0xC000_0200, broadcastAddress: 0xC000_02FF, interfaceAddress: 0xC000_020A, netmask: 0xFFFF_FF00
        )
        let found = up.map {
            NetworkProfile(interfaceName: $0, ipAddress: "192.0.2.10", network: network, connectionType: $0 == "en0" ? .wifi : .ethernet)
        }
        #expect(NetworkProfileManager.inPickOrder(found).map(\.interfaceName) == expected)
    }

    /// Numbered by hand, or a bridge that took over `en0`'s address: it can be the Mac's only network.
    @Test func aBridgeWithARouterIsTheMacsNetworkWhateverItsNumber() {
        #expect(!NetworkUtilities.isVirtualMachineBridge("bridge100") { _ in "192.0.2.1" })
        #expect(NetworkUtilities.isVirtualMachineBridge("bridge100") { _ in nil })
    }

    /// An older version saved the bridge, and the updated app starts without a network. No Mac has a `bridge250`.
    @Test func aSavedVirtualMachineBridgeCanBeAddedByHand() throws {
        let defaults = InMemoryDefaults()
        let network = NetworkUtilities.IPv4Network(
            networkAddress: 0xC000_0200, broadcastAddress: 0xC000_02FF, interfaceAddress: 0xC000_020A, netmask: 0xFFFF_FF00
        )
        let bridge = NetworkProfile(interfaceName: "bridge250", ipAddress: "192.0.2.10", network: network, connectionType: .ethernet)
        let saved = try #require(makeManager(defaults: defaults, localProfile: bridge).localProfile)
        let manager = makeManager(defaults: defaults)

        let added = try #require(manager.addProfile(gateway: saved.gatewayIP, subnet: saved.subnet, name: "Lab"))

        #expect(added.id == saved.id)
        #expect(added.discoveryMethod == .manual, "Scan refuses a detected network that is gone")
        #expect(manager.removeProfile(id: added.id))
    }

    /// The real list, on a Mac with a virtual machine running.
    @Test(.enabled(if: NetworkUtilities.upInterfaceIPv4s().contains { $0.name == "bridge100" }))
    func thisMacsVirtualMachineBridgeIsNotANetwork() {
        #expect(!NetworkProfileManager.detectActiveProfiles().contains { $0.interfaceName == "bridge100" })
    }
}
