import Testing
import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore
import NetworkScanKit
import SwiftData

// MARK: - Mock Scheduler

@MainActor
private final class MockScanSchedulerService: ScanSchedulerServiceProtocol {
    var scheduleCallCount = 0
    var mockDiff = ScanDiff(newDevices: [], removedDevices: [], changedDevices: [])

    func scheduleNextScan(interval: TimeInterval) {
        scheduleCallCount += 1
    }

    func getLastScanDiff() -> ScanDiff? {
        mockDiff
    }

}

// MARK: - Tests

@MainActor
struct ScheduledScanViewModelTests {
    /// Each view model listens to its own dispatcher, never the app's.
    private func makeVM(
        scheduler: MockScanSchedulerService = MockScanSchedulerService(),
        discovery: MockDeviceDiscoveryService = MockDeviceDiscoveryService(),
        dispatcher: DeviceEventDispatcher = DeviceEventDispatcher()
    ) -> ScheduledScanViewModel {
        ScheduledScanViewModel(scheduler: scheduler, discovery: discovery, dispatcher: dispatcher)
    }

    @Test func initialStateIsNotScanning() {
        let vm = makeVM()
        #expect(vm.isScanning == false)
    }

    @Test func initialStateHasNoHistory() {
        let vm = makeVM()
        #expect(vm.scanHistory.isEmpty)
    }

    @Test func runScanNowCallsDiscovery() async {
        let mockDiscovery = MockDeviceDiscoveryService()
        let vm = makeVM(discovery: mockDiscovery)
        await vm.runScanNow()
        #expect(mockDiscovery.scanCallCount == 1)
    }

    /// A scan that finished and was retracted before Run Scan Now went on (a join, #628) is not
    /// shown as a scan with no changes.
    @Test(.timeLimit(.minutes(1))) func runScanNowWhoseScanWasRetractedSinceShowsNoScan() async {
        let discovery = GatedDiscoveryService()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        let viewModel = ScheduledScanViewModel(
            scheduler: MockScanSchedulerService(), discovery: discovery, currentNetwork: { nil }, dispatcher: DeviceEventDispatcher(),
            latestScan: { nil }, scan: { await refresh.scanned($0)?.finished }
        )
        let before = viewModel.lastDiff?.scannedAt
        let asked = Task { await viewModel.runScanNow() }
        await waitUntil { discovery.isScanning }
        discovery.scansAreStale = true
        discovery.endScan()
        await asked.value

        #expect(viewModel.lastDiff?.scannedAt == before)
    }

    /// #718: asked for during the launch scan, the scan runs after it instead of being ignored,
    /// and its own completion is the one shown.
    @Test(.timeLimit(.minutes(1))) func runScanNowDuringTheLaunchScanRunsItsOwnScanAfterIt() async {
        let discovery = GatedDiscoveryService()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        let viewModel = ScheduledScanViewModel(
            scheduler: MockScanSchedulerService(), discovery: discovery, currentNetwork: { nil }, dispatcher: DeviceEventDispatcher(),
            latestScan: { nil }, scan: { await refresh.scanned($0)?.finished }
        )
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        let first = Date(timeIntervalSince1970: 1000), second = Date(timeIntervalSince1970: 2000)
        discovery.clock = { first }

        let asked = Task { await viewModel.runScanNow() }
        // Set before it waits its turn, with no suspension between.
        await waitUntil { viewModel.isScanning }
        discovery.endScan()
        await waitUntil({ discovery.scans.count == 2 }, timeout: .milliseconds(500))
        discovery.clock = { second }
        let opener = Task {
            while !Task.isCancelled {
                discovery.endScan()
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        await launch.value
        await asked.value
        opener.cancel()

        #expect(discovery.scans.count == 2, "its own scan, once the launch scan has ended")
        #expect(viewModel.lastDiff?.scannedAt == second, "and its own scan is the one it shows")
    }

    /// #718: its own scan dropped, it does not show the launch scan before it as its result.
    @Test(.timeLimit(.minutes(1))) func runScanNowWhoseOwnScanIsDroppedShowsNoScanOfItsOwn() async {
        let discovery = GatedDiscoveryService()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        let viewModel = ScheduledScanViewModel(
            scheduler: MockScanSchedulerService(), discovery: discovery, currentNetwork: { nil }, dispatcher: DeviceEventDispatcher(),
            latestScan: { nil }, scan: { await refresh.scanned($0)?.finished }
        )
        // What the screen shows before: the stored history can hold an earlier scan.
        let shownBefore = viewModel.lastDiff?.scannedAt
        let launchScan = Date(timeIntervalSince1970: 1000)
        discovery.clock = { launchScan }
        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        let asked = Task { await viewModel.runScanNow() }
        await waitUntil { viewModel.isScanning }
        discovery.endScan()
        await waitUntil({ discovery.scans.count == 2 }, timeout: .milliseconds(500))
        discovery.endScan(dropped: true)
        await launch.value
        await asked.value

        #expect(discovery.scans.count == 2)
        #expect(discovery.lastScanDate == launchScan, "the launch scan ran to the end")
        #expect(viewModel.lastDiff?.scannedAt != launchScan, "which is not the scan asked for here")
        #expect(viewModel.lastDiff?.scannedAt == shownBefore)
    }

    @Test func toggleEnabledFlipsState() {
        let vm = makeVM()
        let initial = vm.isEnabled
        vm.toggleEnabled()
        #expect(vm.isEnabled == !initial)
    }

    @Test func toggleEnabledSchedulesWhenTurningOn() {
        let mockScheduler = MockScanSchedulerService()
        let vm = makeVM(scheduler: mockScheduler)
        // Ensure disabled first
        if vm.isEnabled {
            vm.toggleEnabled()
        }
        mockScheduler.scheduleCallCount = 0

        vm.toggleEnabled() // turn on
        #expect(mockScheduler.scheduleCallCount == 1)
    }

    @Test func clearHistoryEmptiesHistory() throws {
        let suite = "ScheduledScanViewModelTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dispatcher = DeviceEventDispatcher()
        let vm = makeVM(dispatcher: dispatcher)
        let container = try ModelContainer(for: LocalDevice.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let reconciler = ScanReconciler(context: ModelContext(container), history: ScanHistory(defaults: defaults), dispatcher: dispatcher)
        let network = UUID()
        func device(_ ip: String) -> DiscoveredDevice {
            DiscoveredDevice(ipAddress: ip, hostname: "host-\(ip)", vendor: nil, macAddress: nil, latency: 1, discoveredAt: Date(),
                             source: .local, networkProfileID: network)
        }
        let start = Date()
        try reconciler.reconcile([device("10.0.0.1")], networkProfileID: network, scanDate: start, now: start)
        let later = start.addingTimeInterval(600)
        try reconciler.reconcile([device("10.0.0.1"), device("10.0.0.2")], networkProfileID: network, scanDate: later, now: later)
        #expect(vm.scanHistory.count == 1)
        vm.clearHistory()
        #expect(vm.scanHistory.isEmpty)
    }

    @Test func statusTextWhenDisabled() {
        let vm = makeVM()
        if vm.isEnabled {
            vm.toggleEnabled()
        }
        #expect(vm.statusText.lowercased().contains("disabled"))
    }

    @Test func statusTextWhenEnabled() {
        let vm = makeVM()
        if !vm.isEnabled {
            vm.toggleEnabled()
        }
        #expect(vm.statusText.lowercased().contains("scanning every"))
    }
}
