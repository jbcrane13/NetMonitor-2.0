import Foundation
import NetMonitorCore
import NetworkScanKit
import Testing
@testable import NetMonitor_iOS

/// #718, review round 7: a scan dropped while the app is not active is still owed its replacement,
/// and a network's replacement is discharged only by the reconcile of that very scan.
@Suite("Scan recovery: parked drops and exact discharge")
@MainActor
struct ScanRecoveryIdentityTests {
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
    private static let home = UUID()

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
    private final class State {
        var scanned: [UUID?] = []
        var isActive = true
    }

    private let quiet = Quiet()
    private let state = State()

    private func makeRecovery() -> ScanRecovery {
        let recovery = ScanRecovery(
            generation: JoinGeneration(), quietSleep: { [quiet] _ in await quiet.wait() }, isActive: { [state] in state.isActive }
        )
        recovery.phonesNetwork = { Self.home }
        recovery.rescan = { [state] in state.scanned.append($0?.id) }
        return recovery
    }

    /// Ends quiet periods until `count` replacements have started or the time is up.
    private func replacements(_ count: Int, within timeout: Duration = .milliseconds(500)) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while state.scanned.count < count, ContinuousClock.now < deadline {
            quiet.end()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func scan(_ second: Double) -> FinishedScan {
        FinishedScan(date: Date(timeIntervalSince1970: second), token: nil, devices: [])
    }

    // MARK: - Dropped while the app is not active

    @Test(.timeLimit(.minutes(1))) func aManualScanDroppedWhileInactiveIsReplacedOnceActive() async {
        let recovery = makeRecovery()
        // Control Center is open when the path changes under a manual network's scan.
        state.isActive = false
        recovery.scanDropped(Self.office)
        await replacements(1, within: .milliseconds(100))
        let whileInactive = state.scanned.count
        let spent = recovery.attempts

        state.isActive = true
        recovery.returnedToForeground()
        await replacements(1)

        #expect(whileInactive == 0, "nothing starts while the app is not active")
        #expect(spent == 0, "and no attempt is spent")
        #expect(state.scanned == [Self.office.id])
    }

    @Test(.timeLimit(.minutes(1))) func aReplacementDroppedWhileInactiveIsReplacedOnceActive() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        await replacements(1)
        // The replacement runs; the app goes inactive and the path changes under it.
        state.isActive = false
        recovery.scanDropped(Self.office)
        await replacements(2, within: .milliseconds(100))
        let whileInactive = state.scanned.count

        state.isActive = true
        recovery.returnedToForeground()
        await replacements(2)

        #expect(whileInactive == 1)
        #expect(state.scanned == [Self.office.id, Self.office.id])
    }

    @Test(.timeLimit(.minutes(1))) func aLocalScanDroppedWhileOnlyInactiveIsReplacedOnceActive() async {
        let recovery = makeRecovery()
        state.isActive = false
        recovery.scanDropped(nil)

        // Active again with no return from the background: no automatic scan follows.
        state.isActive = true
        recovery.returnedToForeground()
        await replacements(1)

        #expect(state.scanned == [nil])
    }

    @Test(.timeLimit(.minutes(1))) func aLocalScanDroppedInTheBackgroundIsCoveredByTheReturnsScan() async {
        let recovery = makeRecovery()
        state.isActive = false
        recovery.scanDropped(nil)
        recovery.scanDropped(Self.office)

        // Back from the background: the return's own scan of the phone's network starts.
        state.isActive = true
        recovery.returnedToForeground()
        recovery.scanSuperseded()
        await replacements(2, within: .milliseconds(150))

        #expect(state.scanned == [Self.office.id], "one scan of the phone's network, the return's; the manual one is still replaced")
    }

    @Test(.timeLimit(.minutes(1))) func aReplacementNoLongerOwedIsNotBroughtBackByARefusal() async {
        let recovery = makeRecovery()
        recovery.scanDropped(nil)
        await replacements(1)
        // While that replacement waits its turn, the refresh scans the phone's network instead.
        recovery.scanSuperseded()
        state.isActive = false
        let admitted = recovery.admitReplacement(of: nil)

        state.isActive = true
        recovery.returnedToForeground()
        await replacements(2, within: .milliseconds(150))

        #expect(!admitted)
        #expect(state.scanned.count == 1, "nothing is owed, so nothing more is scanned")
    }

    /// Active all along: the refresh scanned the phone's network while the replacement waited its
    /// turn, so the replacement starts no scan of its own.
    @Test(.timeLimit(.minutes(1))) func aReplacementNoLongerOwedIsRefusedWhileActiveToo() async {
        let recovery = makeRecovery()
        recovery.scanDropped(nil)
        await replacements(1)
        recovery.scanSuperseded()

        #expect(!recovery.admitReplacement(of: nil))
    }

    /// The office network's debt was ended by a saved scan while its replacement waited; then the
    /// network came to be owed again. The waiting replacement belongs to the ended debt.
    @Test(.timeLimit(.minutes(1))) func aReplacementOfAnEndedDebtIsRefusedThoughItsNetworkIsOwedAgain() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        await replacements(1)
        recovery.scanSaved(networks: [Self.office.id], date: Date(timeIntervalSince1970: 5))
        recovery.scanDropped(Self.office)
        let admittedForTheEndedDebt = recovery.admitReplacement(of: Self.office)
        // The new debt's own replacement comes once the path is quiet.
        await replacements(2)
        let admittedForTheNewDebt = recovery.admitReplacement(of: Self.office)

        #expect(!admittedForTheEndedDebt)
        #expect(admittedForTheNewDebt)
        #expect(state.scanned == [Self.office.id, Self.office.id])
    }

    @Test(.timeLimit(.minutes(1))) func anEarlierScansRowsDoNotEndAReplacementAwaitingItsOwnReconcile() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        await replacements(1)
        recovery.replacementCompleted(of: Self.office, scan: Self.scan(20))
        // An earlier scan of the same network, with rows, is reconciled before the replacement.
        recovery.scanSaved(networks: [Self.office.id], date: Date(timeIntervalSince1970: 5))
        let afterTheEarlierSave = recovery.attempts
        recovery.scanSaved(networks: [Self.office.id], date: Date(timeIntervalSince1970: 20))

        #expect(afterTheEarlierSave == 1)
        #expect(recovery.attempts == 0)
    }

    // MARK: - Discharged by its own scan's reconcile only

    @Test(.timeLimit(.minutes(1))) func anotherScansReconcileDoesNotEndAReplacementNotYetSaved() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        await replacements(1)
        recovery.replacementCompleted(of: Self.office, scan: Self.scan(10))
        // An older scan, of another network, is reconciled first.
        recovery.scanSaved(networks: [Self.lab.id], date: Date(timeIntervalSince1970: 5))
        let afterTheOtherSave = recovery.attempts
        // The replacement is retracted before it is saved, twice over: the count goes on.
        recovery.scanDropped(Self.office)
        await replacements(2)
        recovery.replacementCompleted(of: Self.office, scan: Self.scan(20))
        recovery.scanSaved(networks: [], date: Date(timeIntervalSince1970: 6))
        recovery.scanDropped(Self.office)
        await replacements(3, within: .milliseconds(150))

        #expect(afterTheOtherSave == 1, "the office network's replacement is still counted")
        #expect(state.scanned.count == ReplacementScans.maxAttempts, "no more than that until its own scan is saved")
    }

    @Test(.timeLimit(.minutes(1))) func aReplacementsOwnReconcileEndsItEvenWithNoDevices() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        await replacements(1)
        recovery.replacementCompleted(of: Self.office, scan: Self.scan(10))
        recovery.scanSaved(networks: [], date: Date(timeIntervalSince1970: 10))

        #expect(recovery.attempts == 0)
    }

    /// The office replacement finished but was never saved (published over before the updater
    /// took it, or given up after failed saves); an unrelated scan is reconciled later. The office
    /// network was not reconciled, so it is scanned again, within its attempts.
    @Test(.timeLimit(.minutes(1))) func aReplacementNeverSavedIsOwedAgainWhenALaterUnrelatedScanIsSaved() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        await replacements(1)
        recovery.replacementCompleted(of: Self.office, scan: Self.scan(10))
        recovery.scanSaved(networks: [Self.lab.id], date: Date(timeIntervalSince1970: 30))
        await replacements(2)
        let afterTheFirstLoss = state.scanned
        // The second replacement is lost the same way: the attempts are spent, nothing more starts.
        recovery.replacementCompleted(of: Self.office, scan: Self.scan(40))
        recovery.scanSaved(networks: [], date: Date(timeIntervalSince1970: 50))
        await replacements(3, within: .milliseconds(150))

        #expect(afterTheFirstLoss == [Self.office.id, Self.office.id], "not discharged by the unrelated save")
        #expect(state.scanned.count == ReplacementScans.maxAttempts, "and not retried without end")
    }

    @Test(.timeLimit(.minutes(1))) func aReplacementNeverSavedIsCoveredByALaterSavedScanOfItsOwnNetwork() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        await replacements(1)
        recovery.replacementCompleted(of: Self.office, scan: Self.scan(10))
        recovery.scanSaved(networks: [Self.office.id], date: Date(timeIntervalSince1970: 30))
        await replacements(2, within: .milliseconds(150))

        #expect(state.scanned.count == 1)
        #expect(recovery.attempts == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aReplacementReportedAfterALaterUnrelatedSaveIsOwedAgain() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        await replacements(1)
        recovery.scanSaved(networks: [Self.lab.id], date: Date(timeIntervalSince1970: 30))
        recovery.replacementCompleted(of: Self.office, scan: Self.scan(10))
        await replacements(2)

        #expect(state.scanned == [Self.office.id, Self.office.id])
    }

    @Test(.timeLimit(.minutes(1))) func aReconcileThatArrivesBeforeTheReplacementReportsStillEndsIt() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        await replacements(1)
        // The saved-device updater reconciles the scan before its caller has resumed.
        recovery.scanSaved(networks: [], date: Date(timeIntervalSince1970: 10))
        let before = recovery.attempts
        recovery.replacementCompleted(of: Self.office, scan: Self.scan(10))

        #expect(before == 1)
        #expect(recovery.attempts == 0)
    }

    @Test(.timeLimit(.minutes(1))) func aSavedScanOfANetworkStillEndsItsReplacementByItsDevices() async {
        let recovery = makeRecovery()
        recovery.scanDropped(Self.office)
        recovery.scanDropped(nil)
        // Scans someone else started, of those networks, are reconciled with devices.
        recovery.scanSaved(networks: [Self.office.id], date: Date(timeIntervalSince1970: 3))
        recovery.scanSaved(networks: [Self.home], date: Date(timeIntervalSince1970: 4))
        await replacements(1, within: .milliseconds(150))

        #expect(state.scanned.isEmpty)
        #expect(recovery.attempts == 0)
    }
}
