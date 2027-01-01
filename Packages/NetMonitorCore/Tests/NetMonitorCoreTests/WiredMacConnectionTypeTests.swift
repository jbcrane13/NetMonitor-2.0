#if os(macOS)
import CoreWLAN
import Foundation
@testable import NetMonitorCore
import Testing

/// #1229: a Mac mini's `en0` is its cable, a MacBook's is its Wi-Fi.
@Suite("Wired Mac connection type (#1229)")
struct WiredMacConnectionTypeTests {
    /// Only the type leaves this: a failed check prints what it holds, and the networks hold real addresses.
    private static func detectedEn0() -> ConnectionType? {
        NetworkProfileManager.detectActiveProfiles().first { $0.interfaceName == "en0" }?.connectionType
    }

    @Test(.enabled("en0 isn't live on this Mac") { detectedEn0() != nil })
    func thisMacsEn0IsWiFiExactlyWhenCoreWLANNamesIt() {
        let type = Self.detectedEn0(), isWiFi = CWWiFiClient.shared().interface()?.interfaceName == "en0"
        #expect(type == (isWiFi ? .wifi : .ethernet))
    }

    /// The rule: `en0` is Ethernet only if macOS says so. No answer leaves it Wi-Fi.
    @Test(arguments: [
        ("en0", true, .ethernet), ("en0", false, .wifi), ("en1", true, .ethernet), ("en1", false, .ethernet), ("pdp_ip0", true, .cellular)
    ] as [(String, Bool, ConnectionType)])
    func onlyEn0FollowsMacOS(interface: String, en0IsEthernet: Bool, type: ConnectionType) {
        #expect(NetworkProfileManager.detectedType(of: interface, en0IsEthernet: en0IsEthernet) == type)
    }

    private static func network(on interface: String, _ type: ConnectionType) -> NetworkProfile {
        NetworkProfile(interfaceName: interface, ipAddress: "192.0.2.10", network: NetworkUtilities.IPv4Network(
            networkAddress: 0xC000_0200, broadcastAddress: 0xC000_02FF, interfaceAddress: 0xC000_020A, netmask: ~255
        ), connectionType: type)
    }

    /// The first network is the one the Mac uses, and its devices are saved under its id.
    @Test func theCableStillComesFirst() {
        let order = [("en1", .ethernet), ("en0", .ethernet), ("pdp_ip0", .cellular)].map(Self.network)
            .sorted { NetworkProfileManager.sortPriority($0) < NetworkProfileManager.sortPriority($1) }
        #expect(order.map(\.interfaceName) == ["en0", "en1", "pdp_ip0"])
    }

    @MainActor
    @Test func aNetworkSavedAsWiFiKeepsItsIDAndDevicesAsEthernet() throws {
        let defaults = InMemoryDefaults(), old = Self.network(on: "en0", .wifi), new = Self.network(on: "en0", .ethernet)
        let before = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [old] })
        let saved = try #require(before.localProfile), scanned = Date(timeIntervalSince1970: 1_790_000_000)
        before.updateProfileScanInfo(id: saved.id, lastScanned: scanned, deviceCount: 7)

        let after = try #require(NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [new] }).localProfile)
        #expect(saved.name.hasPrefix("Wi-Fi") && after.name.hasPrefix("Ethernet") && after.connectionType == .ethernet)
        #expect(after.id == saved.id && after.deviceCount == 7 && after.lastScanned == scanned && after.customName == nil)
    }
}
#endif
