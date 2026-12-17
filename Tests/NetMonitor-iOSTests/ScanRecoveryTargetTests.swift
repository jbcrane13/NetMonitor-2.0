import Foundation
import NetMonitorCore
import NetworkScanKit
import Testing
@testable import NetMonitor_iOS

/// #718, review round 6: each dropped scan's network is owed its own replacement (#628), and one
/// whose turn comes while the app is in the background is neither started nor spent.
@Suite("Scan recovery: one replacement per network")
@MainActor
struct ScanRecoveryTargetTests {
    private static func manual(_ third: UInt32, _ name: String) -> NetworkProfile {
        let base: UInt32 = 0xAC10_0000 | (third << 8)
        return NetworkProfile(
            id: UUID(), interfaceName: "manual-\(third)", ipAddress: "172.16.\(third).7",
            network: NetworkUtilities.IPv4Network(
                networkAddress: base, broadcastAddress: base | 0xFF, interfaceAddress: base | 0x07, netmask: 0xFFFF_FF00
            ),
            connectionType: .wifi, name: name, gatewayIP: "172.16.\(third).1", subnet: "172.16.\(third).0/24", isLocal: false,
            discoveryMethod: .manual
        )
    }

    private static let office = manual(1, "Office")
    private static let lab = manual(2, "Lab")
    /// The ID of the network the phone is on.
    private static let home = UUID()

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

    @MainActor
    private final class Scanned {
        var networks: [UUID?] = []
    }

    @MainActor
    private final class Foreground {
        var isActive = true
    }

    @MainActor
    private final class Count {
        var value = 0
    }

    private let quiet = Quiet()
    private let scanned = Scanned()
    private let foreground = Foreground()
    /// Replacements that have run to their wait for a turn (`queued`).
    private let waitingATurn = Count()

    private func makeRecovery() -> ScanRecovery {
        let recovery = ScanRecovery(
            generation: JoinGeneration(), quietSleep: { [quiet] _ in await quiet.wait() }, isActive: { [foreground] in foreground.isActive }
        )
        recovery.phonesNetwork = { Self.home }
        recovery.rescan = { [scanned] in scanned.networks.append($0?.id) }
        return recovery
    }

    /// Ends quiet periods until `count` replacements have started or the time is up.
    private func replacements(_ count: Int, within timeout: Duration = .milliseconds(500)) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while scanned.networks.count < count, ContinuousClock.now < deadline {
            quiet.end()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Each network's own replacement

    @Test(.timeLimit(.minutes(1))) func aSavedScanOfAManualNetworkLeavesThePhonesNetworkItsReplacement() async {
        let recovery = makeRecovery()
        recovery.scanDropped(nil)
        // An unrelated manual network's scan is reconciled before the quiet period is over.
        recovery.scanSaved(networks: [Self.office.id])
        await replacements(1)

        #expect(scanned.networks == [nil], "nil: the network the phone is on")
    }

    @Test(.timeLimit(.minutes(1))) func twoManualNetworksDroppedInOneQuietPeriodAreBothScannedAgain() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        recovery.scanDropped(Self.lab)
        await replacements(2)

        #expect(Set(scanned.networks) == [Self.office.id, Self.lab.id])
        #expect(scanned.networks.count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func thePhonesNetworkAndAManualOneDroppedTogetherAreBothScannedAgain() async {
        let recovery = makeRecovery()
        recovery.scanDropped(nil)
        recovery.scanDropped(Self.office)
        await replacements(2)

        #expect(Set(scanned.networks) == [nil, Self.office.id])
        #expect(scanned.networks.count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func aSavedScanOfThePhonesNetworkEndsItsReplacementOnly() async {
        let recovery = makeRecovery()
        recovery.scanDropped(nil)
        recovery.scanDropped(Self.office)
        recovery.scanSaved(networks: [Self.home])
        await replacements(2, within: .milliseconds(150))

        #expect(scanned.networks == [Self.office.id])
    }

    @Test(.timeLimit(.minutes(1))) func twoDropsOfOneNetworkInOneQuietPeriodShareAReplacement() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        recovery.scanDropped(Self.office)
        await replacements(2, within: .milliseconds(150))

        #expect(scanned.networks == [Self.office.id])
    }

    // MARK: - A replacement that finds nothing

    @Test(.timeLimit(.minutes(1))) func aReplacementThatFindsNoDevicesStillEndsWhatItsNetworkIsOwed() async {
        let recovery = makeRecovery()
        // More rounds than `ReplacementScans.maxAttempts`: each replacement runs to the end and its
        // empty scan is reconciled, which names no network.
        for round in 1...3 {
            recovery.scanDropped(Self.office)
            await replacements(round)
            let date = Date(timeIntervalSince1970: Double(round))
            recovery.replacementCompleted(of: Self.office, scan: FinishedScan(date: date, token: nil, devices: []))
            recovery.scanSaved(networks: [], date: date)
        }

        #expect(scanned.networks == [Self.office.id, Self.office.id, Self.office.id])
        #expect(recovery.attempts == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aReplacementRetractedBeforeItIsSavedStaysCounted() async {
        let recovery = makeRecovery()
        // Each replacement runs to the end and is then dropped before its rows are saved.
        for round in 1...3 {
            recovery.scanDropped(Self.office)
            await replacements(round, within: .milliseconds(150))
            let date = Date(timeIntervalSince1970: Double(round))
            recovery.replacementCompleted(of: Self.office, scan: FinishedScan(date: date, token: nil, devices: []))
        }
        // An unrelated scan is reconciled; none of the retracted replacements was.
        recovery.scanSaved(networks: [], date: Date(timeIntervalSince1970: 99))

        #expect(scanned.networks.count == ReplacementScans.maxAttempts, "no more than that until one is saved")
    }

    @Test(.timeLimit(.minutes(1))) func anEmptySavedScanEndsNoReplacementStillWaiting() async {
        let recovery = makeRecovery()
        recovery.scanDropped(nil)
        recovery.scanDropped(Self.office)
        recovery.scanSaved(networks: [])
        await replacements(2)

        #expect(Set(scanned.networks) == [nil, Self.office.id])
    }

    // MARK: - A turn that comes in the background

    private func queued(_ recovery: ScanRecovery, _ discovery: GatedDiscoveryService) {
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        recovery.rescan = { [scanned, waitingATurn] profile in
            scanned.networks.append(profile?.id)
            Task {
                // The test shares the main actor: it sees the count only once this task has
                // suspended, in its wait for a turn or in its scan.
                waitingATurn.value += 1
                if let scan = await refresh.replaceDroppedScan(of: profile, admit: { recovery.admitReplacement(of: profile) }) {
                    recovery.replacementCompleted(of: profile, scan: scan)
                }
            }
        }
    }

    /// Ends every scan until `requests` have returned, so a failing run ends too.
    private func end(_ discovery: GatedDiscoveryService, _ requests: Task<Void, Never>...) async {
        let opener = Task {
            while !Task.isCancelled {
                discovery.endScan()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        for request in requests {
            await request.value
        }
        opener.cancel()
    }

    @Test(.timeLimit(.minutes(1))) func aLocalReplacementWhoseTurnComesInTheBackgroundIsNotStartedNorSpent() async {
        let recovery = makeRecovery()
        let discovery = GatedDiscoveryService()
        queued(recovery, discovery)
        let other = Task { await discovery.scanNetwork(profile: Self.office) }
        await waitUntil { discovery.isScanning }
        recovery.scanDropped(nil)
        // The replacement is waiting its turn behind the other scan when the app is put away.
        await replacements(1)
        await waitUntil { waitingATurn.value == 1 }
        let waitingItsTurn = waitingATurn.value
        foreground.isActive = false
        discovery.endScan()
        await other.value
        await waitUntil({ discovery.scans.count == 2 || recovery.attempts == 0 }, timeout: .milliseconds(500))
        let started = discovery.scans.count
        let spent = recovery.attempts
        await end(discovery)

        #expect(waitingItsTurn == 1)
        #expect(started == 1, "no scan starts in the background")
        #expect(spent == 0, "and the attempt is given back")
    }

    /// Refused at admission while the app is only inactive (Control Center, a system alert): no
    /// return from the background follows, so no automatic scan stands in for it.
    @Test(.timeLimit(.minutes(1))) func aLocalReplacementRefusedWhileInactiveIsScheduledAgainOnceActive() async {
        let recovery = makeRecovery()
        recovery.scanDropped(nil)
        await replacements(1)
        foreground.isActive = false
        let admitted = recovery.admitReplacement(of: nil)

        foreground.isActive = true
        recovery.returnedToForeground()
        await replacements(2)

        #expect(!admitted)
        #expect(scanned.networks == [nil, nil], "the phone's network is still owed its scan")
    }

    @Test(.timeLimit(.minutes(1))) func aReturnsOwnScanStandsInForAParkedLocalReplacement() async {
        let recovery = makeRecovery()
        recovery.scanDropped(nil)
        await replacements(1)
        foreground.isActive = false
        _ = recovery.admitReplacement(of: nil)

        // Back from the background: the return's scan of the phone's network starts.
        foreground.isActive = true
        recovery.returnedToForeground()
        recovery.scanSuperseded()
        await replacements(2, within: .milliseconds(150))

        #expect(scanned.networks == [nil], "one scan after the return, not two")
    }

    @Test(.timeLimit(.minutes(1))) func aManualReplacementNotStartedInTheBackgroundIsOwedAgainOnTheReturn() async {
        let recovery = makeRecovery()
        let discovery = GatedDiscoveryService()
        queued(recovery, discovery)
        let other = Task { await discovery.scanNetwork(profile: nil) }
        await waitUntil { discovery.isScanning }
        recovery.scanDropped(Self.lab)
        await replacements(1)
        await waitUntil { waitingATurn.value == 1 }
        foreground.isActive = false
        discovery.endScan()
        await other.value
        await waitUntil({ discovery.scans.count == 2 || recovery.attempts == 0 }, timeout: .milliseconds(500))
        let startedInTheBackground = discovery.scans.count

        // Back in the foreground, with no automatic scan (another scan of the phone's network
        // was running, or automatic scans are off).
        foreground.isActive = true
        recovery.returnedToForeground()
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        while discovery.scans.count < 2, ContinuousClock.now < deadline {
            quiet.end()
            try? await Task.sleep(for: .milliseconds(5))
        }
        let scannedAfterTheReturn = discovery.scans.map { $0?.id }
        await end(discovery)

        #expect(startedInTheBackground == 1)
        #expect(scannedAfterTheReturn == [nil, Self.lab.id], "the manual network is still owed its scan")
    }
}
