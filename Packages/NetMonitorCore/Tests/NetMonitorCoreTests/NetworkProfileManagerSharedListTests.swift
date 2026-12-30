import Foundation
@testable import NetMonitorCore
import Testing

/// Each screen, the network-change monitor and the Mac connection keep their own copy of one saved list (#1122).
@MainActor
struct NetworkProfileManagerSharedListTests {
    @Test func aRefreshKeepsWhatAnotherCopySaved() throws {
        let list = try SharedList()
        list.older.detectLocalNetwork()
        #expect(list.saved == list.expected)
    }

    @Test func returningToTheAppKeepsWhatAnotherCopySaved() throws {
        let list = try SharedList()
        list.monitor(list.older) { _ in }.checkNow()
        #expect(list.saved == list.expected)
    }

    /// A Mac's own interface is usually called en0, like the phone's.
    @Test func aNetworkFromAPairedMacAndOneAddedOnTheMapBothStay() throws {
        let list = try SharedList()
        list.older.upsertCompanionProfile(gateway: "198.18.0.1", subnet: "198.18.0.0/24", name: "Example Mac", interfaceName: "en0")
        #expect(list.saved == list.expected + ["198.18.0.0/24 -"])
        list.map.detectLocalNetwork()
        #expect(list.saved == list.expected + ["198.18.0.0/24 -"])
    }

    /// The Mac is on the network the user adds, before or after that, and then moves to another one.
    @Test(arguments: [true, false]) func aPairedMacLeavesANetworkTheUserAddedAlone(macFirst: Bool) throws {
        let list = try SharedList()
        func macReports(_ net: String) {
            list.older.upsertCompanionProfile(gateway: "\(net).1", subnet: "\(net).0/24", name: "Example Mac", interfaceName: "en0")
        }
        if macFirst { macReports("198.18.0") }
        let lab = try #require(list.map.addProfile(gateway: "198.18.0.1", subnet: "198.18.0.0/24", name: "Example Lab"))
        macReports("198.18.0")
        macReports("192.0.2")
        list.map.detectLocalNetwork()
        #expect(list.saved == list.expected + ["198.18.0.0/24 -", "192.0.2.0/24 -"])
        #expect(NetworkProfileManager.savedProfiles(in: list.defaults).contains(lab), "The same name and id")
    }

    @Test func addingANetworkKeepsWhatAnotherCopySaved() throws {
        let list = try SharedList()
        #expect(list.older.addProfile(gateway: "198.18.0.1", subnet: "198.18.0.0/24", name: "Example Lab") != nil)
        #expect(list.saved == list.expected + ["198.18.0.0/24 -"])
    }

    @Test func removingANetworkAnotherCopyAddedKeepsTheRest() throws {
        let list = try SharedList()
        #expect(list.older.removeProfile(id: list.office.id))
        #expect(list.saved == ["203.0.113.0/24 7"])
    }

    @Test func recordingAScanKeepsTheOtherNetworksAndTheirResults() throws {
        let list = try SharedList()
        list.older.updateProfileScanInfo(id: list.office.id, lastScanned: Date(), deviceCount: 3)
        #expect(list.saved == ["203.0.113.0/24 7", "198.51.100.0/24 3"])
    }

    @Test func eachCopyKeepsItsOwnActiveNetworkWithItsNewestDetails() throws {
        let list = try SharedList()
        #expect(list.map.switchProfile(id: list.office.id))
        list.older.updateProfileScanInfo(id: list.office.id, lastScanned: Date(), deviceCount: 3)
        list.map.detectLocalNetwork()
        #expect(list.map.activeProfile?.id == list.office.id)
        #expect(list.map.activeProfile?.deviceCount == 3)
        #expect(list.older.activeProfile?.subnet == "203.0.113.0/24")
    }

    @Test(arguments: [nil, Data(), Data("{oops".utf8), Data("[]".utf8)])
    func aMissingUnreadableOrEmptyListKeepsTheOneInMemory(bytes: Data?) throws {
        let list = try SharedList()
        list.defaults.set(bytes, forKey: SharedList.key)
        list.map.detectLocalNetwork()
        #expect(list.saved == list.expected)
    }

    /// UI tests give a fixed list at launch, which hides everything saved after it.
    @Test func aListThatNeverChangesDoesNotUndoWhatThisCopyAdded() throws {
        let suite = "SharedList.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = try #require(FixedListDefaults(suiteName: suite))
        let copy = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [SharedList.home] })
        let office = try #require(copy.addProfile(gateway: "198.51.100.1", subnet: "198.51.100.0/24", name: "Example Office"))
        copy.detectLocalNetwork()
        copy.detectLocalNetwork()
        #expect(copy.profiles.contains { $0.id == office.id })
    }

    /// Another screen sees the move first, and the app is then opened offline: the monitor announces the
    /// new network once the device is on it, because the announcement starts its scan.
    @Test func openingTheAppOfflineDoesNotUseUpTheMoveToAnotherNetwork() throws {
        let list = try SharedList()
        var announced: [String] = []
        let monitor = list.monitor(list.older) { announced.append($0.subnet) }
        list.live.value = [SharedList.away]
        list.map.detectLocalNetwork()
        list.live.value = []
        monitor.checkNow()
        #expect(announced.isEmpty)
        list.live.value = [SharedList.away]
        monitor.checkNow()
        #expect(announced == ["192.0.2.0/24"])
    }
}

/// `older` was made first; `map` then added Example Office and recorded a scan of home with 7 devices.
@MainActor
private final class SharedList {
    nonisolated static let key = "netmonitor.networkProfiles"
    nonisolated static let home = profile("203.0.113.20", 0xCB00_7100)
    nonisolated static let away = profile("192.0.2.20", 0xC000_0200)
    let expected = ["203.0.113.0/24 7", "198.51.100.0/24 -"]
    let suite = "SharedList.\(UUID().uuidString)"
    let defaults: UserDefaults
    let live = LiveNetworks()
    let older: NetworkProfileManager
    let map: NetworkProfileManager
    let office: NetworkProfile

    init() throws {
        let live = live
        defaults = try #require(UserDefaults(suiteName: suite))
        older = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { live.value })
        map = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { live.value })
        office = try #require(map.addProfile(gateway: "198.51.100.1", subnet: "198.51.100.0/24", name: "Example Office"))
        try map.updateProfileScanInfo(id: #require(map.localProfile).id, lastScanned: Date(), deviceCount: 7)
    }

    deinit { UserDefaults().removePersistentDomain(forName: suite) }

    /// The saved networks, each with its device count.
    var saved: [String] {
        NetworkProfileManager.savedProfiles(in: defaults).map { "\($0.subnet) \($0.deviceCount.map(String.init) ?? "-")" }
    }

    func monitor(_ copy: NetworkProfileManager, onChange: @escaping @MainActor (NetworkProfile) -> Void) -> LocalNetworkChangeMonitor {
        LocalNetworkChangeMonitor(profileManager: copy, pathEvents: AsyncStream { $0.finish() }, onChange: onChange)
    }

    nonisolated private static func profile(_ address: String, _ network: UInt32) -> NetworkProfile {
        NetworkProfile(
            interfaceName: "en0", ipAddress: address,
            network: .init(networkAddress: network, broadcastAddress: network | 0xFF, interfaceAddress: network + 20, netmask: 0xFFFF_FF00),
            connectionType: .wifi
        )
    }
}

private final class LiveNetworks: @unchecked Sendable {
    var value = [SharedList.home]
}

private final class FixedListDefaults: UserDefaults, @unchecked Sendable {
    private let fixed = try? JSONEncoder().encode([SharedList.home])
    override func data(forKey key: String) -> Data? { key == SharedList.key ? fixed : super.data(forKey: key) }
}
