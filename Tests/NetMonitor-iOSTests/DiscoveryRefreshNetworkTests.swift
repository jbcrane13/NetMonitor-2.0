import Foundation
import NetMonitorCore
import NetworkScanKit
import Testing
@testable import NetMonitor_iOS

/// #718, review round 5: which network a scan was of, a replacement that has to wait, and a request
/// cancelled behind the automatic scans.
@Suite("Discovery refresh and other networks")
@MainActor
struct DiscoveryRefreshNetworkTests {
    private static let branch = NetworkProfile(
        id: UUID(), interfaceName: "en0", ipAddress: "172.16.1.7",
        network: NetworkUtilities.IPv4Network(
            networkAddress: 0xAC10_0100, broadcastAddress: 0xAC10_01FF, interfaceAddress: 0xAC10_0107, netmask: 0xFFFF_FF00
        ),
        connectionType: .wifi, name: "Branch", gatewayIP: "172.16.1.1", subnet: "172.16.1.0/24", isLocal: false, discoveryMethod: .manual
    )

    private let discovery = GatedDiscoveryService()

    @MainActor
    private final class Count {
        var value = 0
    }

    /// The quiet period before a replacement: over when the test says so.
    private final class Quiet: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.withLock { waiting.append(continuation) }
            }
        }

        func end() {
            let ended = lock.withLock {
                defer { waiting = [] }
                return waiting
            }
            ended.forEach { $0.resume() }
        }
    }

    /// Starts `work` and returns once it has run to its first wait: the test and the work share
    /// the main actor, so the test goes on only when the work has suspended.
    private func waiting(_ work: @escaping @MainActor () async -> Void) async -> Task<Void, Never> {
        let started = Count()
        let task = Task {
            started.value += 1
            await work()
        }
        await waitUntil { started.value == 1 }
        return task
    }

    /// Ends every scan (and quiet period) until `requests` have returned, so a failing run ends too.
    private func end(_ requests: [Task<Void, Never>], _ quiet: Quiet? = nil) async {
        let opener = Task {
            while !Task.isCancelled {
                quiet?.end()
                discovery.endScan()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        for request in requests {
            await request.value
        }
        opener.cancel()
    }

    // MARK: - A scan of another network is not the refresh

    @Test(.timeLimit(.minutes(1))) func aManualNetworksScanEndingDuringARequestIsNotTheRefresh() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        let manual = Task { _ = await refresh.scan(Self.branch) }
        await waitUntil { discovery.isScanning }
        // Waits for the manual network's scan, which is not of the phone's network.
        let launch = Task { await refresh.request(.launch) }
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(50))
        discovery.endScan()
        await waitUntil({ discovery.scans.count == 2 }, timeout: .milliseconds(500))
        let scanned = discovery.scans.map { $0?.id }
        await end([manual, launch])

        #expect(scanned == [Self.branch.id, nil], "the phone's network is still scanned")
    }

    @Test(.timeLimit(.minutes(1))) func aFreshScanOfAManualNetworkDoesNotExcuseAMapEntry() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        let manual = Task { _ = await refresh.scan(Self.branch) }
        await waitUntil { discovery.isScanning }
        discovery.endScan()
        await manual.value

        let entry = Task { await refresh.request(.mapEntry) }
        await waitUntil({ discovery.scans.count == 2 }, timeout: .milliseconds(500))
        let scanned = discovery.scans.map { $0?.id }
        await end([entry])

        #expect(scanned == [Self.branch.id, nil], "a minute-old scan of another network is not a scan of this one")
    }

    @Test(.timeLimit(.minutes(1))) func aFreshScanOfThePhonesNetworkByItsSavedProfileExcusesAMapEntry() async {
        let home = NetworkProfile(
            id: UUID(), interfaceName: "en0", ipAddress: "192.168.1.7",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC0A8_0100, broadcastAddress: 0xC0A8_01FF, interfaceAddress: 0xC0A8_0107, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi, name: "Home", gatewayIP: "192.168.1.1", subnet: "192.168.1.0/24", isLocal: true, discoveryMethod: .auto
        )
        let refresh = DiscoveryRefresh(discovery: discovery, network: { home })
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        discovery.endScan()
        await launch.value

        let entry = Task { await refresh.request(.mapEntry) }
        await waitUntil({ discovery.scans.count == 2 }, timeout: .milliseconds(100))
        let started = discovery.scans.count
        await end([entry])

        #expect(started == 1)
    }

    // MARK: - A replacement for the phone's network waits its turn (#628)

    private func recovery(
        _ quiet: Quiet, _ refresh: DiscoveryRefresh, isActive: @escaping @MainActor () -> Bool = { true }
    ) -> ScanRecovery {
        let recovery = ScanRecovery(generation: JoinGeneration(), quietSleep: { _ in await quiet.wait() }, isActive: isActive)
        refresh.runReplacements(for: recovery)
        discovery.onDropped = { recovery.scanDropped($0) }
        return recovery
    }

    @Test(.timeLimit(.minutes(1))) func aDroppedLocalScansReplacementWaitsForAManualNetworksScan() async {
        let quiet = Quiet()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        _ = recovery(quiet, refresh)
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        discovery.endScan(dropped: true)
        await launch.value

        // A manual network is scanned during the quiet period, and still is when it ends.
        let manual = Task { _ = await refresh.scan(Self.branch) }
        await waitUntil { discovery.isScanning }
        quiet.end()
        await waitUntil({ discovery.scans.count > 2 }, timeout: .milliseconds(100))
        discovery.endScan()
        await waitUntil({ discovery.scans.count == 3 }, timeout: .milliseconds(500))
        let scanned = discovery.scans.map { $0?.id }
        await end([manual], quiet)

        #expect(scanned == [nil, Self.branch.id, nil], "the manual network's scan does not cover the phone's network")
    }

    @MainActor
    private final class App {
        var isActive = true
        var timesAsked = 0
    }

    /// The app leaves the foreground while the replacement waits behind another scan.
    @Test(.timeLimit(.minutes(1))) func aReplacementWhoseTurnComesInTheBackgroundStartsNoScan() async {
        let quiet = Quiet()
        let app = App()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        _ = recovery(quiet, refresh, isActive: {
            app.timesAsked += 1
            return app.isActive
        })
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        discovery.endScan(dropped: true)
        await launch.value
        let manual = Task { _ = await refresh.scan(Self.branch) }
        await waitUntil { discovery.isScanning }
        // Asked when the scan is dropped, and again when the quiet period ends: from then it waits.
        await waitUntil {
            quiet.end()
            return app.timesAsked == 2
        }
        #expect(app.timesAsked == 2)

        app.isActive = false
        discovery.endScan()
        await waitUntil({ discovery.scans.count == 3 }, timeout: .milliseconds(200))
        let scanned = discovery.scans.map { $0?.id }
        await end([manual], quiet)

        #expect(scanned == [nil, Self.branch.id])
    }

    @Test(.timeLimit(.minutes(1))) func aManualNetworksScanEndedByANetworkChangeIsScannedAgainAfterTheNewNetwork() async {
        let quiet = Quiet()
        // As the service's network-change scan: the running scan ends as dropped, then the
        // network joined is scanned.
        let joined = DiscoveryRefresh(discovery: discovery, network: { nil }, rescan: { [discovery] profile, _ in
            discovery.endScan(dropped: true)
            await waitUntil { !discovery.isScanning }
            await discovery.scanNetwork(profile: profile)
        })
        _ = recovery(quiet, joined)
        let manual = Task { _ = await joined.scan(Self.branch) }
        await waitUntil { discovery.isScanning }

        let change = Task { await joined.networkChanged(to: nil) }
        await waitUntil({ discovery.scans.count == 2 }, timeout: .milliseconds(500))
        discovery.endScan()
        await change.value
        quiet.end()
        await waitUntil({ discovery.scans.count == 3 }, timeout: .milliseconds(500))
        let scanned = discovery.scans.map { $0?.id }
        await end([manual], quiet)

        #expect(scanned == [Self.branch.id, nil, Self.branch.id])
    }

    // MARK: - A return while a request waits behind another scan

    /// A Map entry waits behind a manual network's scan; the app returns from the background, which
    /// drops that scan. Returns once the scan of the phone's network that follows has started.
    private func returnWhileAMapEntryWaits(_ refresh: DiscoveryRefresh) async -> [Task<Void, Never>] {
        let manual = Task { _ = await refresh.scan(Self.branch) }
        await waitUntil { discovery.isScanning }
        let entry = await waiting { await refresh.request(.mapEntry) }
        let returned = await waiting { await refresh.request(.foregroundReturn) }
        discovery.endScan(dropped: true)
        await waitUntil({ discovery.scans.count == 2 }, timeout: .milliseconds(500))
        return [manual, entry, returned]
    }

    @Test(.timeLimit(.minutes(1))) func aReturnWhileAMapEntryWaitsBehindAManualScanGetsOneScan() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        let requests = await returnWhileAMapEntryWaits(refresh)
        discovery.endScan()
        await waitUntil({ discovery.scans.count == 3 }, timeout: .milliseconds(150))
        let scanned = discovery.scans.map { $0?.id }
        await end(requests)

        #expect(scanned == [Self.branch.id, nil], "the scan that started after the return covers it")
    }

    @Test(.timeLimit(.minutes(1))) func aSecondReturnDuringThatScanStillGetsOneMore() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        var requests = await returnWhileAMapEntryWaits(refresh)
        await requests.append(waiting { await refresh.request(.foregroundReturn) })
        discovery.endScan(dropped: true)
        await waitUntil({ discovery.scans.count == 3 }, timeout: .milliseconds(500))
        discovery.endScan()
        await waitUntil({ discovery.scans.count == 4 }, timeout: .milliseconds(150))
        let scanned = discovery.scans.map { $0?.id }
        await end(requests)

        #expect(scanned == [Self.branch.id, nil, nil])
    }

    // MARK: - Cancelled behind the automatic scans

    @Test(.timeLimit(.minutes(1))) func aScanRequestCancelledBehindTheLaunchScanReturnsWithoutEndingIt() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        let returned = Count()
        let picked = Task {
            _ = await refresh.scan(Self.branch)
            returned.value += 1
        }
        await waitUntil({ returned.value == 1 }, timeout: .milliseconds(50))

        picked.cancel()
        await waitUntil({ returned.value == 1 }, timeout: .milliseconds(500))
        let returnedInTime = returned.value
        let stillScanning = discovery.isScanning
        await end([launch, picked])

        #expect(returnedInTime == 1, "a cancelled request does not wait out the launch scan")
        #expect(stillScanning, "which goes on")
        #expect(discovery.scans.count == 1, "and the cancelled request starts no scan")
        #expect(discovery.lastScanDate != nil)
    }

    @Test(.timeLimit(.minutes(1))) func aMapEntryCancelledBehindTheLaunchScanReturnsWithoutEndingIt() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        let returned = Count()
        // As the Map's `.task` does; the view goes away while the launch scan runs.
        let entry = Task {
            await refresh.request(.mapEntry)
            returned.value += 1
        }
        await waitUntil({ returned.value == 1 }, timeout: .milliseconds(50))

        entry.cancel()
        await waitUntil({ returned.value == 1 }, timeout: .milliseconds(500))
        let returnedInTime = returned.value
        let stillScanning = discovery.isScanning
        await end([launch, entry])

        #expect(returnedInTime == 1, "a cancelled Map entry does not wait out the launch scan")
        #expect(stillScanning, "which goes on")
        #expect(discovery.scans.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aCancelledMapEntryThatStartedTheScanReturnsWithoutEndingIt() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        let returned = Count()
        // As the Map's `.task` does: no scan has completed, so this entry starts one.
        let entry = Task {
            await refresh.request(.mapEntry)
            returned.value += 1
        }
        await waitUntil { discovery.isScanning }

        entry.cancel()
        await waitUntil({ returned.value == 1 }, timeout: .milliseconds(500))
        let returnedInTime = returned.value
        let stillScanning = discovery.isScanning
        // Another Map entry shares the scan the cancelled one started.
        let other = await waiting { await refresh.request(.mapEntry) }
        await end([entry, other])

        #expect(returnedInTime == 1, "the cancelled Map entry does not wait out its scan")
        #expect(stillScanning, "which goes on")
        #expect(discovery.scans.count == 1)
        #expect(discovery.lastScanDate != nil, "and runs to the end")
    }

    // MARK: - The phone moves while a scan of its network waits a turn (review round 7)

    private static func local(_ third: UInt32) -> NetworkProfile {
        let base: UInt32 = 0xC0A8_0000 | (third << 8)
        return NetworkProfile(
            id: UUID(), interfaceName: "en0", ipAddress: "192.168.\(third).7",
            network: NetworkUtilities.IPv4Network(
                networkAddress: base, broadcastAddress: base | 0xFF, interfaceAddress: base | 0x07, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi, name: "Wi-Fi \(third)", gatewayIP: "192.168.\(third).1", subnet: "192.168.\(third).0/24",
            isLocal: true, discoveryMethod: .auto
        )
    }

    @MainActor
    private final class Phone {
        var network: NetworkProfile?
    }

    @MainActor
    private final class Result {
        var scanned: Scanned?
    }

    @Test(.timeLimit(.minutes(1))) func aScanOfThePhonesNetworkAskedForBeforeItMovedScansTheNetworkJoined() async {
        let before = Self.local(1), joined = Self.local(2)
        let phone = Phone()
        phone.network = before
        let refresh = DiscoveryRefresh(discovery: discovery, network: { phone.network })
        let running = Task { _ = await refresh.scan(Self.branch) }
        await waitUntil { discovery.isScanning }
        // Run Scan Now, or the Map's button on the phone's network: the profile is read before the wait.
        let result = Result()
        let asked = await waiting { result.scanned = await refresh.scanned(before) }

        phone.network = joined
        discovery.endScan()
        await waitUntil({ discovery.scans.count == 2 }, timeout: .milliseconds(500))
        let scanned = discovery.scans.map { $0?.id }
        await end([running, asked])

        #expect(scanned == [Self.branch.id, joined.id], "the old network's addresses are not probed on the new one")
        #expect(result.scanned?.network?.id == joined.id, "and the caller is told which network was scanned")
    }

    @Test(.timeLimit(.minutes(1))) func aManualNetworkAskedForBeforeThePhoneMovedIsStillTheOneScanned() async {
        let before = Self.local(1), joined = Self.local(2)
        let phone = Phone()
        phone.network = before
        let refresh = DiscoveryRefresh(discovery: discovery, network: { phone.network })
        let running = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        let result = Result()
        let asked = await waiting { result.scanned = await refresh.scanned(Self.branch) }

        phone.network = joined
        discovery.endScan()
        await waitUntil({ discovery.scans.count == 2 }, timeout: .milliseconds(500))
        let scanned = discovery.scans.map { $0?.id }
        await end([running, asked])

        #expect(scanned == [before.id, Self.branch.id], "a network someone picked is never swapped for the phone's")
        #expect(result.scanned?.network?.id == Self.branch.id)
    }

    // MARK: - What a scan asked for reports

    @Test(.timeLimit(.minutes(1))) func aStoppedScanIsNotReportedAsOneThatRanToTheEnd() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        // An earlier scan ran to the end and is still current.
        let earlier = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        discovery.endScan()
        await earlier.value

        let outcome = Count()
        let asked = Task { outcome.value = await refresh.scan(Self.branch) ? 1 : -1 }
        await waitUntil { discovery.isScanning }
        discovery.stopScan()
        await asked.value

        #expect(outcome.value == -1)
    }
}

// MARK: - The phone moves to a network not saved yet (review round 8)

extension DiscoveryRefreshNetworkTests {
    /// The network joined is not saved yet, so none is detected: the profile read before the wait
    /// is still not scanned.
    @Test(.timeLimit(.minutes(1))) func aScanOfThePhonesNetworkAskedForBeforeItMovedToAnUnsavedNetworkScansNoOldAddresses() async {
        let before = Self.local(1)
        let phone = Phone()
        phone.network = before
        let refresh = DiscoveryRefresh(discovery: discovery, network: { phone.network })
        let running = Task { _ = await refresh.scan(Self.branch) }
        await waitUntil { discovery.isScanning }
        let result = Result()
        let asked = await waiting { result.scanned = await refresh.scanned(before) }

        phone.network = nil
        discovery.endScan()
        await waitUntil({ discovery.scans.count == 2 }, timeout: .milliseconds(500))
        let scanned = discovery.scans.map { $0?.id }
        await end([running, asked])

        #expect(scanned == [Self.branch.id, nil], "whatever subnet the phone is on, not the network it left")
    }
}

// MARK: - No network named, and no network at all

extension DiscoveryRefreshNetworkTests {
    /// The profile manager saves the cellular interface as the local network when it is the only one.
    private static let cellular = NetworkProfile(
        id: UUID(), interfaceName: "pdp_ip0", ipAddress: "10.80.3.7",
        network: NetworkUtilities.IPv4Network(
            networkAddress: 0x0A50_0307, broadcastAddress: 0x0A50_0307, interfaceAddress: 0x0A50_0307, netmask: 0xFFFF_FFFF
        ),
        connectionType: .cellular, name: "Cellular", gatewayIP: "10.80.3.7", subnet: "10.80.3.7/32", isLocal: true, discoveryMethod: .auto
    )

    /// Makes the request, ends the one scan it may start, and returns the networks scanned so far.
    private func networksScanned(after trigger: DiscoveryRefresh.Trigger, in refresh: DiscoveryRefresh) async -> [UUID?] {
        let before = discovery.scans.count
        let request = Task { await refresh.request(trigger) }
        await waitUntil({ discovery.scans.count > before }, timeout: .milliseconds(200))
        await end([request])
        return discovery.scans.map { $0?.id }
    }

    /// The Map lists the devices of the network now saved, and that scan's devices carry none.
    @Test(.timeLimit(.minutes(1))) func aFreshScanWithNoNetworkNamedDoesNotExcuseAMapEntryOnceTheNetworkIsSaved() async {
        let home = Self.local(1)
        let phone = Phone()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { phone.network })
        #expect(await networksScanned(after: .launch, in: refresh) == [nil])
        #expect(await networksScanned(after: .mapEntry, in: refresh) == [nil], "while none is saved, it is the phone's network's scan")

        phone.network = home

        #expect(await networksScanned(after: .mapEntry, in: refresh) == [nil, home.id])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [DiscoveryRefresh.Trigger.launch, .foregroundReturn, .mapEntry])
    func noScanStartsByItselfWithoutALocalNetwork(_ trigger: DiscoveryRefresh.Trigger) async {
        let phone = Phone()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { phone.network }, detectsSubnet: { false })
        #expect(await networksScanned(after: trigger, in: refresh).isEmpty, "there is only a guessed subnet to scan")

        // The next request is not held up by the one that had nothing to scan.
        phone.network = Self.local(1)
        #expect(await networksScanned(after: trigger, in: refresh) == [phone.network?.id])
    }

    @Test(.timeLimit(.minutes(1))) func noScanStartsByItselfOnCellular() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { Self.cellular }, detectsSubnet: { false })
        #expect(await networksScanned(after: .launch, in: refresh).isEmpty)
        #expect(await networksScanned(after: .foregroundReturn, in: refresh).isEmpty)
    }

    private static func vpn(_ interface: String) -> NetworkProfile {
        NetworkProfile(
            id: UUID(), interfaceName: interface, ipAddress: "10.8.0.7",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0x0A08_0000, broadcastAddress: 0x0A08_00FF, interfaceAddress: 0x0A08_0007, netmask: 0xFFFF_FF00
            ),
            connectionType: .ethernet, name: "VPN", gatewayIP: "10.8.0.1", subnet: "10.8.0.0/24", isLocal: true, discoveryMethod: .auto
        )
    }

    /// A VPN's interface is typed as wired and ranks above cellular, so it is the network detected.
    @Test(.timeLimit(.minutes(1)), arguments: ["utun4", "ipsec0", "ppp0"])
    func noScanStartsByItselfOnAVPNOverCellular(_ interface: String) async {
        let tunnel = Self.vpn(interface)
        let refresh = DiscoveryRefresh(discovery: discovery, network: { tunnel }, detectsSubnet: { false })
        for trigger in [DiscoveryRefresh.Trigger.launch, .foregroundReturn, .mapEntry] {
            _ = await networksScanned(after: trigger, in: refresh)
            #expect(discovery.scans.isEmpty, "\(trigger)")
        }
        await end([Task { await refresh.networkChanged(to: tunnel) }])
        #expect(discovery.scans.isEmpty, "a network change")
    }

    /// With a VPN on over Wi-Fi both interfaces are up, Wi-Fi first: the network saved, and scanned,
    /// is the Wi-Fi one.
    @Test(.timeLimit(.minutes(1))) func aVPNOverWiFiStillScansTheWiFiNetwork() async throws {
        let suite = "refresh-vpn-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let interfaces = [Self.local(1), Self.vpn("utun4")]
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { interfaces })
        let wifi = try #require(manager.localProfile)
        #expect(wifi.interfaceName == "en0")
        let refresh = DiscoveryRefresh(discovery: discovery, network: {
            CurrentNetwork.detected(active: { interfaces }, saved: { NetworkProfileManager.savedLocalProfile(in: defaults) })
        }, detectsSubnet: { false })
        #expect(await networksScanned(after: .launch, in: refresh) == [wifi.id])
        #expect(await networksScanned(after: .foregroundReturn, in: refresh) == [wifi.id, wifi.id])
    }

    @Test(.timeLimit(.minutes(1))) func leavingWiFiForCellularStartsNoScan() async {
        let phone = Phone()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { phone.network }, detectsSubnet: { false })
        phone.network = Self.cellular
        await end([Task { await refresh.networkChanged(to: Self.cellular) }])
        #expect(discovery.scans.isEmpty)

        phone.network = Self.local(1)
        await end([Task { await refresh.networkChanged(to: phone.network) }])
        #expect(discovery.scans.map { $0?.id } == [phone.network?.id], "back on Wi-Fi, the change scans")
    }

    /// A Wi-Fi scan dropped by leaving for cellular asks for a replacement of the phone's network.
    @Test(.timeLimit(.minutes(1))) func aDroppedScanIsNotReplacedOnCellular() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { Self.cellular }, detectsSubnet: { false })
        await end([Task { await refresh.runReplacement(of: nil, isActive: { true }) }])
        #expect(discovery.scans.isEmpty)

        await end([Task { await refresh.runReplacement(of: Self.branch, isActive: { true }) }])
        #expect(discovery.scans.map { $0?.id } == [Self.branch.id], "a network picked by hand may be reached another way")
    }

    /// A replacement skipped there leaves the chain its attempts for the next Wi-Fi network.
    @Test(.timeLimit(.minutes(1))) func aReplacementSkippedOnCellularIsNotAnAttempt() async {
        let phone = Phone()
        phone.network = Self.local(1)
        let quiet = Quiet()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { phone.network }, detectsSubnet: { false })
        let recovery = self.recovery(quiet, refresh)
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        phone.network = Self.cellular
        discovery.endScan(dropped: true)
        await launch.value
        #expect(recovery.attempts == 1, "a replacement is waiting")

        await waitUntil {
            quiet.end()
            return recovery.attempts == 0
        }
        #expect(recovery.attempts == 0)
        #expect(discovery.scans.count == 1)
    }

    /// The phone leaves Wi-Fi while the replacement waits behind another scan.
    @Test(.timeLimit(.minutes(1))) func aReplacementWhoseTurnComesOnCellularStartsNoScan() async {
        let phone = Phone()
        phone.network = Self.local(1)
        let refresh = DiscoveryRefresh(discovery: discovery, network: { phone.network }, detectsSubnet: { false })
        let manual = await waiting { _ = await refresh.scan(Self.branch) }
        let replacement = await waiting { await refresh.runReplacement(of: nil, isActive: { true }) }
        phone.network = Self.cellular
        await end([manual, replacement])
        #expect(discovery.scans.map { $0?.id } == [Self.branch.id])
    }

    @Test(.timeLimit(.minutes(1))) func aWiFiNetworkNotSavedYetIsStillScanned() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil }, detectsSubnet: { true })
        #expect(await networksScanned(after: .launch, in: refresh) == [nil])
    }

    @Test(.timeLimit(.minutes(1))) func aScanSomeoneAskedForRunsWithoutALocalNetwork() async {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil }, detectsSubnet: { false })
        let asked = Task { _ = await refresh.scan(Self.branch) }
        await waitUntil({ discovery.isScanning }, timeout: .milliseconds(200))
        await end([asked])
        #expect(discovery.scans.map { $0?.id } == [Self.branch.id], "a network picked by hand may be reached another way")
    }
}
