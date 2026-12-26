import Foundation
import Network
import NetworkScanKit
import os
import Testing
@testable import NetMonitorCore

/// #886: browsers start off the main thread. Every browser here is a fake: no DNS-SD.
@Suite("Bonjour browser starts")
@MainActor
struct BonjourDiscoveryStartTests {
    private let tier1 = 6
    private let all = 18

    private func service(_ browsers: FakeBrowsers, cap: Duration = .seconds(10), tier2: Duration = .seconds(60)) -> BonjourDiscoveryService {
        BonjourDiscoveryService(makeBrowser: browsers.make, startCap: cap, tier2Delay: tier2)
    }

    @Test func startReturnsWhileABrowserStartIsHeld() async {
        let browsers = FakeBrowsers(holding: [1])
        let bonjour = service(browsers)

        let before = ContinuousClock.now
        bonjour.startDiscovery()

        // A caller that waited would sit out the fake's whole 20 s hold.
        #expect(ContinuousClock.now - before < .seconds(10), "the caller waited for the start")
        #expect(bonjour.isDiscovering)
        browsers.release()
        await bonjour.browsersStarted()
        #expect(browsers.startedCount == tier1)
    }

    @Test func resultsFromAnEarlierBrowserArriveWhileALaterOneIsSlow() async {
        let browsers = FakeBrowsers(holding: [2])
        let bonjour = service(browsers)
        bonjour.startDiscovery()
        await waitUntil { browsers.startedCount == 2 }

        browsers.find("printer", on: 0)

        await waitUntil { !bonjour.discoveredServices.isEmpty }
        #expect(bonjour.discoveredServices.map(\.name) == ["printer"])
        browsers.release()
    }

    @Test func aStopBetweenTheSecondAndThirdStartLeavesNothingRunning() async {
        let browsers = FakeBrowsers(holding: [2])
        let bonjour = service(browsers)
        bonjour.startDiscovery()
        await waitUntil { browsers.startedCount == 2 }

        bonjour.stopDiscovery()
        browsers.release()

        await waitUntil { browsers.cancelledCount == 2 }
        #expect(browsers.startedCount == 2, "no start after the stop")
        #expect(browsers.cancelledCount == 2)
    }

    @Test func aStopBeforeTheFirstStartStartsNothing() async {
        let browsers = FakeBrowsers(holding: [1])
        let bonjour = service(browsers)
        bonjour.startDiscovery()
        await waitUntil { browsers.startedCount == 1 }
        bonjour.startDiscovery()
        bonjour.stopDiscovery()

        browsers.release()

        await waitUntil { browsers.cancelledCount == 1 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(browsers.startedCount == 1, "the second browse never started")
    }

    @Test func aRestartDuringASlowStartKeepsOnlyTheNewBrowse() async {
        let browsers = FakeBrowsers(holding: [1])
        let bonjour = service(browsers)
        bonjour.startDiscovery()
        await waitUntil { browsers.startedCount == 1 }

        bonjour.startDiscovery()
        browsers.release()
        await bonjour.browsersStarted()
        browsers.find("old", on: 0)
        browsers.find("new", on: 1)

        await waitUntil { !bonjour.discoveredServices.isEmpty }
        #expect(browsers.startedCount == 1 + tier1)
        #expect(browsers.cancelledCount == 1)
        #expect(bonjour.discoveredServices.map(\.name) == ["new"])
    }

    @Test func releasingTheServiceCancelsItsBrowsers() async {
        let browsers = FakeBrowsers()
        var bonjour: BonjourDiscoveryService? = service(browsers)
        bonjour?.startDiscovery()
        await bonjour?.browsersStarted()

        bonjour = nil

        await waitUntil { browsers.cancelledCount == tier1 }
        #expect(browsers.cancelledCount == tier1)
    }

    @Test func releasingTheServiceDuringASlowStartLeavesNothingRunning() async {
        let browsers = FakeBrowsers(holding: [1])
        var bonjour: BonjourDiscoveryService? = service(browsers)
        bonjour?.startDiscovery()
        await waitUntil { browsers.startedCount == 1 }

        bonjour = nil
        browsers.release()

        await waitUntil { browsers.cancelledCount == 1 }
        #expect(browsers.startedCount == 1, "no start after the release")
        #expect(browsers.cancelledCount == 1)
    }

    @Test func withFastStartsAScanKeepsMainsTiming() async {
        let browsers = FakeBrowsers()
        let startedAtRun = OSAllocatedUnfairLock(initialState: 0)
        let discovery = DeviceDiscoveryService(
            userDefaults: UserDefaults(suiteName: "bonjour-start-\(UUID().uuidString)") ?? .standard,
            joinClock: NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream), postScanDeadline: .seconds(5),
            enrich: { _, _, _ in },
            pipelineFactory: { _, _ in
                let phase = CountingPhase(runs: startedAtRun, value: { browsers.startedCount })
                return ScanPipeline(steps: [ScanPipeline.Step(phases: [phase], concurrent: false)])
            }
        )
        let bonjour = BonjourDiscoveryService(makeBrowser: browsers.make)
        discovery.bonjourFactory = { bonjour }
        let before = ContinuousClock.now

        await discovery.scanNetwork(subnet: "192.0.2")

        // As on main: the pipeline runs once the first six are up, without waiting for the 3 s
        // group or the 10 s cap.
        #expect(startedAtRun.withLock { $0 } == tier1)
        #expect(ContinuousClock.now - before < .seconds(8))

        // And the other twelve follow 3 s after the first six.
        let browse = BonjourDiscoveryService(makeBrowser: browsers.make)
        let from = ContinuousClock.now
        browse.startDiscovery()
        await waitUntil { browsers.startedCount == tier1 + tier1 + (all - tier1) }
        #expect(ContinuousClock.now - from >= .seconds(3))
        #expect(ContinuousClock.now - from < .seconds(10))
        browse.stopDiscovery()
    }

    @Test func aChangeReplacesTheRecordsAndARemovalForgetsTheService() async {
        let browsers = FakeBrowsers()
        let bonjour = service(browsers)
        bonjour.startDiscovery()
        await bonjour.browsersStarted()

        browsers.report(.added, "printer", txt: ["model": "a"])
        browsers.report(.added, "printer", txt: ["model": "duplicate"])
        browsers.report(.changed, "printer", txt: ["model": "b"])
        await waitUntil { bonjour.discoveredServices.first?.txtRecords == ["model": "b"] }
        #expect(bonjour.discoveredServices.map(\.txtRecords) == [["model": "b"]])

        browsers.report(.removed, "printer")
        await waitUntil { bonjour.discoveredServices.isEmpty }
        #expect(bonjour.discoveredServices.isEmpty)
    }

    @Test func aReportAfterAStopIsDropped() async {
        let browsers = FakeBrowsers()
        let bonjour = service(browsers)
        bonjour.startDiscovery()
        await bonjour.browsersStarted()

        bonjour.stopDiscovery()
        browsers.find("late", on: 0)

        try? await Task.sleep(for: .milliseconds(50))
        #expect(bonjour.discoveredServices.isEmpty)
    }

    // MARK: - Whether a browse can be believed (#897)

    /// The states the first browsers report, by index, and whether an empty result then means anything.
    nonisolated static let states: [([Int: [BonjourChange.Kind]], Bool)] = [
        ([:], false),
        ([0: [.unready], 1: [.unready]], false),
        ([0: [.ready]], true),
        ([0: [.ready, .unready]], false),
        ([0: [.unready], 1: [.ready]], true)
    ]

    @Test(arguments: states)
    func aBrowseIsUsableOnlyWhileABrowserIsReady(reports: [Int: [BonjourChange.Kind]], usable: Bool) async throws {
        let browsers = FakeBrowsers()
        let bonjour = service(browsers)
        bonjour.startDiscovery()
        await bonjour.browsersStarted()

        for (index, kinds) in reports.sorted(by: { $0.key < $1.key }) {
            for kind in kinds {
                browsers.report(kind, "", on: index)
            }
        }
        // A marker behind them, so every report above has been handled.
        browsers.find("marker", on: 2)
        await waitUntil { !bonjour.discoveredServices.isEmpty }
        // waitUntil returns on timeout too: without the marker, no report has been seen.
        try #require(!bonjour.discoveredServices.isEmpty)

        #expect(bonjour.isBrowseUsable == usable)
    }

    @Test func aReplacedBrowsesLateReadyDoesNotCount() async throws {
        let browsers = FakeBrowsers()
        let bonjour = service(browsers)
        bonjour.startDiscovery()
        await bonjour.browsersStarted()
        let replaced = browsers.startedCount
        bonjour.startDiscovery()
        await bonjour.browsersStarted()
        try #require(browsers.startedCount > replaced)

        browsers.report(.ready, "", on: 0)
        browsers.find("marker", on: replaced)
        await waitUntil { !bonjour.discoveredServices.isEmpty }
        try #require(!bonjour.discoveredServices.isEmpty)

        #expect(!bonjour.isBrowseUsable)
    }

    @Test func theAnswerOutlivesTheStopAndTheNextBrowseStartsWithout() async {
        let browsers = FakeBrowsers()
        let bonjour = service(browsers)
        bonjour.startDiscovery()
        await bonjour.browsersStarted()
        browsers.report(.ready, "")
        await waitUntil { bonjour.isBrowseUsable }

        bonjour.stopDiscovery()
        browsers.report(.unready, "")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(bonjour.isBrowseUsable, "the iPhone reads it after stopping the browse")

        bonjour.startDiscovery()
        #expect(!bonjour.isBrowseUsable)
    }

    @Test func theSystemsStatesBecomeReports() {
        func kind(_ state: NWBrowser.State) -> BonjourChange.Kind? {
            BonjourDiscoveryService.kind(of: state)
        }
        #expect(kind(.ready) == .ready)
        // -65570: kDNSServiceErr_PolicyDenied, Local Network access refused.
        #expect(kind(.waiting(.dns(-65570))) == .unready)
        #expect(kind(.failed(.dns(-65563))) == .unready)
        #expect(kind(.setup) == nil)
        #expect(kind(.cancelled) == nil)
    }

    enum End: CaseIterable {
        case started, stopped, replaced, callerCancelled, capped
    }

    @Test(arguments: End.allCases)
    func theWaitForTheStartEnds(_ end: End) async {
        // Held twice over: a replaced browse's successor is still starting.
        let browsers = FakeBrowsers(holding: [1, 2])
        let bonjour = service(browsers, cap: end == .capped ? .milliseconds(100) : .seconds(30))
        bonjour.startDiscovery()
        let done = OSAllocatedUnfairLock(initialState: false)
        let wait = Task {
            let cameUp = await bonjour.browsersStarted()
            done.withLock { $0 = true }
            return cameUp
        }
        try? await Task.sleep(for: .milliseconds(20))
        if end != .capped {
            #expect(!done.withLock { $0 })
        }

        switch end {
        case .started: browsers.release(holds: 2)
        case .stopped: bonjour.stopDiscovery()
        case .replaced: bonjour.startDiscovery()
        case .callerCancelled: wait.cancel()
        case .capped: break
        }

        await waitUntil { done.withLock { $0 } }
        #expect(done.withLock { $0 })
        browsers.release(holds: 2)
        #expect(await wait.value == (end == .started))
    }

    @Test func theCapDoesNotUndoABrowseThatIsUp() async {
        let browsers = FakeBrowsers()
        let bonjour = service(browsers, cap: .milliseconds(50))
        bonjour.startDiscovery()
        #expect(await bonjour.browsersStarted())

        try? await Task.sleep(for: .milliseconds(150))

        #expect(await bonjour.browsersStarted())
    }

    @Test func aStopWhileABrowserIsBeingMadeNeverStartsIt() async {
        let browsers = FakeBrowsers(holdingMake: 1)
        let bonjour = service(browsers)
        bonjour.startDiscovery()
        await waitUntil { browsers.madeCount == 1 }

        bonjour.stopDiscovery()
        browsers.release()
        // The next browse starts behind the stopped one on the same queue.
        bonjour.startDiscovery()
        await bonjour.browsersStarted()

        #expect(browsers.startedCount == tier1, "only the new browse's browsers")
    }

    @Test func theLaterTypesDelayCountsFromWhenTheFirstAreUp() async {
        let browsers = FakeBrowsers(holding: [6])
        let bonjour = service(browsers, cap: .milliseconds(50), tier2: .seconds(1))
        bonjour.startDiscovery()
        // Well past the delay and the cap, with the last of the first six still starting.
        try? await Task.sleep(for: .milliseconds(1200))
        #expect(browsers.startedCount == tier1)

        let released = ContinuousClock.now
        browsers.release()

        await waitUntil { browsers.startedCount == all }
        #expect(browsers.startedCount == all)
        #expect(ContinuousClock.now - released >= .seconds(1), "the delay counts from when the first six came up")
    }

    // MARK: - The iPhone's scan

    enum Meanwhile: CaseIterable {
        case nothing, stop, networkChange, secondScan
    }

    @Test(arguments: Meanwhile.allCases)
    func theScanWaitsForTheBrowsers(_ meanwhile: Meanwhile) async {
        let browsers = FakeBrowsers(holding: [1])
        let runs = OSAllocatedUnfairLock(initialState: 0)
        let join = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        let discovery = DeviceDiscoveryService(
            userDefaults: UserDefaults(suiteName: "bonjour-start-\(UUID().uuidString)") ?? .standard,
            joinClock: join, postScanDeadline: .seconds(5), enrich: { _, _, _ in },
            pipelineFactory: { _, _ in
                ScanPipeline(steps: [ScanPipeline.Step(phases: [CountingPhase(runs: runs)], concurrent: false)])
            }
        )
        discovery.bonjourFactory = { BonjourDiscoveryService(makeBrowser: browsers.make) }
        let scan = Task { await discovery.scanNetwork(subnet: "192.0.2") }
        await waitUntil { browsers.startedCount == 1 }
        #expect(runs.withLock { $0 } == 0, "the pipeline waits for the browsers")

        var second: Task<Void, Never>?
        switch meanwhile {
        case .nothing: break
        case .stop: discovery.stopScan()
        case .networkChange: join.generation.advance()
        case .secondScan:
            discovery.stopScan()
            second = Task { await discovery.scanNetwork(subnet: "192.0.2") }
        }
        browsers.release()
        await scan.value
        await second?.value

        let expected = meanwhile == .nothing || meanwhile == .secondScan ? 1 : 0
        #expect(runs.withLock { $0 } == expected)
        #expect(discovery.droppedScanCount == (meanwhile == .networkChange ? 1 : 0))
        #expect(!discovery.isScanning)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Counts its runs in `runs`, or records `value` there when it runs.
private struct CountingPhase: ScanPhase {
    let runs: OSAllocatedUnfairLock<Int>
    var value: (@Sendable () -> Int)?
    let id: ScanPhaseID = .bonjour
    let displayName = "Counting"
    let weight: Double = 1

    func execute(context _: ScanContext, accumulator _: ScanAccumulator, onProgress _: @Sendable (Double) async -> Void) async {
        let recorded = value?()
        runs.withLock { $0 = recorded ?? $0 + 1 }
    }
}

/// Fake browsers. The starts whose number is in `holding` wait for `release()`, each on the
/// control queue as a slow Bonjour service would keep them; none waits more than 20 s.
private final class FakeBrowsers: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let holding: Set<Int>
    private var started: [FakeBrowser] = []
    private var cancels = 0
    private let holdingMake: Int?
    private var made = 0

    init(holding: Set<Int> = [], holdingMake: Int? = nil) {
        self.holding = holding
        self.holdingMake = holdingMake
    }

    var make: BonjourBrowserMaker {
        { [self] type, report in
            let number = lock.withLock {
                made += 1
                return made
            }
            if number == holdingMake {
                _ = gate.wait(timeout: .now() + 20)
            }
            return FakeBrowser(type: type, report: report, owner: self)
        }
    }

    var madeCount: Int {
        lock.withLock { made }
    }

    var startedCount: Int {
        lock.withLock { started.count }
    }

    var cancelledCount: Int {
        lock.withLock { cancels }
    }

    func release(holds: Int = 1) {
        for _ in 0 ..< holds {
            gate.signal()
        }
    }

    func find(_ name: String, on index: Int) {
        let browser = lock.withLock { started[index] }
        browser.report([BonjourChange(kind: .added, name: name, type: browser.type)])
    }

    func report(_ kind: BonjourChange.Kind, _ name: String, txt: [String: String] = [:], on index: Int = 0) {
        let browser = lock.withLock { started[index] }
        browser.report([BonjourChange(kind: kind, name: name, type: browser.type, txtRecords: txt)])
    }

    func starting(_ browser: FakeBrowser) {
        let number = lock.withLock {
            started.append(browser)
            return started.count
        }
        if holding.contains(number) {
            _ = gate.wait(timeout: .now() + 20)
        }
    }

    func cancelling() {
        lock.withLock { cancels += 1 }
    }
}

private final class FakeBrowser: BonjourBrowsing, @unchecked Sendable {
    let type: String
    let report: @Sendable ([BonjourChange]) -> Void
    private let owner: FakeBrowsers

    init(type: String, report: @escaping @Sendable ([BonjourChange]) -> Void, owner: FakeBrowsers) {
        self.type = type
        self.report = report
        self.owner = owner
    }

    func start(queue _: DispatchQueue) {
        owner.starting(self)
    }

    func cancel() {
        owner.cancelling()
    }
}
