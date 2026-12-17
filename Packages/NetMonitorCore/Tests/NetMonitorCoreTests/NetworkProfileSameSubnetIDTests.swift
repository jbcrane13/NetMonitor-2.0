import Foundation
import Testing
@testable import NetMonitorCore

/// The detected network's profile ID is made from interface and subnet (the iPhone has no
/// other identity for it). Two Wi-Fi networks with the same subnet therefore get the same
/// ID, so nothing keyed by it may assume one ID is one network (#728: the scan engine's
/// remembered ports are kept under this ID).
@Suite("NetworkProfileManager: two networks, one subnet")
@MainActor
struct NetworkProfileSameSubnetIDTests {
    private static func wifi(address: UInt32, ip: String) -> NetworkProfile {
        NetworkProfile(
            interfaceName: "en0",
            ipAddress: ip,
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC0A8_0100, broadcastAddress: 0xC0A8_01FF, interfaceAddress: address, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi
        )
    }

    @Test func twoWiFiNetworksWithTheSameSubnetGetTheSameProfileID() throws {
        let suite = "NetworkProfileSameSubnetIDTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // At home, 192.168.1.20 on en0. Then at a cafe whose Wi-Fi is also 192.168.1.0/24.
        let home = Self.wifi(address: 0xC0A8_0114, ip: "192.168.1.20")
        let cafe = Self.wifi(address: 0xC0A8_0137, ip: "192.168.1.55")

        let atHome = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [home] })
        let homeID = try #require(atHome.localProfile?.id)
        let atTheCafe = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [cafe] })
        let cafeID = try #require(atTheCafe.localProfile?.id)

        #expect(homeID == cafeID)
    }
}
