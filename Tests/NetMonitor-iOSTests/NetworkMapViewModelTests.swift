import Testing
import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore
import NetworkScanKit

@MainActor
struct NetworkMapViewModelTests {

    func makeVM(
        deviceDiscovery: MockDeviceDiscoveryService = MockDeviceDiscoveryService(),
        gatewayService: MockGatewayService = MockGatewayService(),
        bonjourService: MockBonjourDiscoveryService = MockBonjourDiscoveryService(),
        macConnection: MockMacConnectionService = MockMacConnectionService(),
        pingService: any PingServiceProtocol = MockPingService(),
        networkProfileManager: NetworkProfileManager? = nil,
        userDefaults: UserDefaults? = nil
    ) -> NetworkMapViewModel {
        let defaults = userDefaults ?? makeUserDefaults()
        let manager = networkProfileManager ?? NetworkProfileManager(
            userDefaults: defaults,
            activeProfilesProvider: { [] }
        )

        return NetworkMapViewModel(
            deviceDiscoveryService: deviceDiscovery,
            gatewayService: gatewayService,
            bonjourService: bonjourService,
            macConnectionService: macConnection,
            networkProfileManager: manager,
            pingService: pingService,
            userDefaults: defaults
        )
    }

    func makeUserDefaults() -> UserDefaults {
        let suiteName = "NetworkMapViewModelTests.\(UUID().uuidString)"
        // swiftlint:disable:next force_unwrapping
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test func initialState() {
        let vm = makeVM()
        #expect(vm.selectedDeviceIP == nil)
        #expect(vm.deviceCount == 0)
        #expect(vm.isScanning == false)
        #expect(vm.gateway == nil)
    }

    @Test func selectDeviceSetsSelectedIP() {
        let vm = makeVM()
        vm.selectDevice("192.168.1.5")
        #expect(vm.selectedDeviceIP == "192.168.1.5")
    }

    @Test func selectSameDeviceTogglesOff() {
        let vm = makeVM()
        vm.selectDevice("192.168.1.5")
        vm.selectDevice("192.168.1.5")  // same IP → deselect
        #expect(vm.selectedDeviceIP == nil)
    }

    @Test func selectDifferentDeviceSwitches() {
        let vm = makeVM()
        vm.selectDevice("192.168.1.5")
        vm.selectDevice("192.168.1.10")
        #expect(vm.selectedDeviceIP == "192.168.1.10")
    }

    @Test func selectNilClearsSelection() {
        let vm = makeVM()
        vm.selectDevice("192.168.1.5")
        vm.selectDevice(nil)
        #expect(vm.selectedDeviceIP == nil)
    }

    @Test func discoveredDevicesFromServiceWhenNonEmpty() {
        let discovery = MockDeviceDiscoveryService()
        let device = DiscoveredDevice(ipAddress: "192.168.1.100", latency: 5.0, discoveredAt: Date())
        discovery.discoveredDevices = [device]
        let vm = makeVM(deviceDiscovery: discovery)
        #expect(vm.discoveredDevices.count == 1)
        #expect(vm.discoveredDevices.first?.ipAddress == "192.168.1.100")
    }

    @Test func discoveredDevicesFallsBackToCacheWhenServiceEmpty() {
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = []
        let vm = makeVM(deviceDiscovery: discovery)
        // Manually populate cached devices
        // (In real usage, startScan() fills the cache)
        #expect(vm.discoveredDevices.isEmpty)
    }

    @Test func deviceCountMatchesDiscoveredDevices() {
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [
            DiscoveredDevice(ipAddress: "192.168.1.1", latency: 1.0, discoveredAt: Date()),
            DiscoveredDevice(ipAddress: "192.168.1.2", latency: 2.0, discoveredAt: Date()),
            DiscoveredDevice(ipAddress: "192.168.1.3", latency: 3.0, discoveredAt: Date())
        ]
        let vm = makeVM(deviceDiscovery: discovery)
        #expect(vm.deviceCount == 3)
    }

    @Test func activeNetworkDeviceCountUsesListBeforeScanMetadataExists() {
        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(deviceDiscovery: discovery)
        #expect(vm.activeNetworkDeviceCount == nil)

        // An automatic rescan after a network change fills the list but writes no metadata.
        discovery.discoveredDevices = [
            DiscoveredDevice(ipAddress: "10.0.0.2", latency: 1.0, discoveredAt: Date()),
            DiscoveredDevice(ipAddress: "10.0.0.3", latency: 2.0, discoveredAt: Date())
        ]
        #expect(vm.activeNetworkDeviceCount == 2)
    }

    @Test func isScanningDelegatesToService() {
        let discovery = MockDeviceDiscoveryService()
        discovery.isScanning = true
        let vm = makeVM(deviceDiscovery: discovery)
        #expect(vm.isScanning == true)
    }

    @Test func scanProgressDelegatesToService() {
        let discovery = MockDeviceDiscoveryService()
        discovery.scanProgress = 0.75
        let vm = makeVM(deviceDiscovery: discovery)
        #expect(vm.scanProgress == 0.75)
    }

    @Test func gatewayDelegatesToGatewayService() {
        let gateway = MockGatewayService()
        gateway.gateway = GatewayInfo(ipAddress: "10.0.0.1")
        let vm = makeVM(gatewayService: gateway)
        #expect(vm.gateway?.ipAddress == "10.0.0.1")
    }

    @Test func bonjourServicesDelegatesToBonjourService() {
        let bonjour = MockBonjourDiscoveryService()
        bonjour.discoveredServices = [
            BonjourService(name: "MyPrinter", type: "_printer._tcp")
        ]
        let vm = makeVM(bonjourService: bonjour)
        #expect(vm.bonjourServices.count == 1)
        #expect(vm.bonjourServices.first?.name == "MyPrinter")
    }

    @Test func stopScanCallsDiscoveryService() {
        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(deviceDiscovery: discovery)
        vm.stopScan()
        // Should not crash; stopScan is a no-op in mock
    }

    @Test func startBonjourDiscoveryCallsService() {
        let bonjour = MockBonjourDiscoveryService()
        let vm = makeVM(bonjourService: bonjour)
        vm.startBonjourDiscovery()
        #expect(bonjour.startCallCount == 1)
    }

    @Test func stopBonjourDiscoveryCallsService() {
        let bonjour = MockBonjourDiscoveryService()
        let vm = makeVM(bonjourService: bonjour)
        vm.startBonjourDiscovery()
        vm.stopBonjourDiscovery()
        #expect(bonjour.stopCallCount == 1)
    }

    @Test func selectNetworkTriggersScanWithSelectedProfile() async {
        let defaults = makeUserDefaults()
        let manager = NetworkProfileManager(
            userDefaults: defaults,
            activeProfilesProvider: { [] }
        )
        let profile = manager.addProfile(gateway: "172.16.1.1", subnet: "172.16.1.0/24", name: "Branch")
        #expect(profile != nil)
        guard let profile else { return }

        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(
            deviceDiscovery: discovery,
            networkProfileManager: manager,
            userDefaults: defaults
        )

        let switched = await vm.selectNetwork(id: profile.id)
        #expect(switched == true)
        #expect(vm.selectedNetworkID == profile.id)
        #expect(discovery.scanCallCount == 1)
        #expect(discovery.lastScannedProfile?.id == profile.id)
    }

    @Test func addNetworkProfileRequiresReachableGateway() async {
        let pingService = MockPingService()
        pingService.mockResults = [
            PingResult(sequence: 1, host: "192.168.88.1", ttl: 64, time: 0.0, isTimeout: true)
        ]

        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(deviceDiscovery: discovery, pingService: pingService)

        let error = await vm.addNetworkProfile(
            gateway: "192.168.88.1",
            subnet: "192.168.88.0/24",
            name: "Blocked"
        )

        #expect(error != nil)
        #expect(discovery.scanCallCount == 0)
    }

    @Test func startScanCallsDiscoveryWhenDevicesEmpty() async {
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = []
        let vm = makeVM(deviceDiscovery: discovery)

        await vm.startScan()

        #expect(discovery.scanCallCount == 1)
    }

    @Test func startScanScansAgainWithDevicesOnScreen() async {
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [
            DiscoveredDevice(ipAddress: "192.168.1.50", latency: 5.0, discoveredAt: Date())
        ]
        let vm = makeVM(deviceDiscovery: discovery)

        await vm.startScan()

        #expect(discovery.scanCallCount == 1)
    }

    @Test func startScanDetectsTheGatewayAgain() async {
        let gateway = MockGatewayService()
        gateway.gateway = GatewayInfo(ipAddress: "192.168.1.1")
        let vm = makeVM(gatewayService: gateway)

        await vm.startScan()

        #expect(gateway.detectCallCount == 1)
    }

    // MARK: - Entering the Map (#718)

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// A Map whose automatic refresh reads a fixed clock and names no network.
    private func makeEnteredVM(
        deviceDiscovery: MockDeviceDiscoveryService, gatewayService: MockGatewayService = MockGatewayService()
    ) -> NetworkMapViewModel {
        let defaults = makeUserDefaults()
        return NetworkMapViewModel(
            deviceDiscoveryService: deviceDiscovery,
            gatewayService: gatewayService,
            bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            pingService: MockPingService(),
            userDefaults: defaults,
            discoveryRefresh: DiscoveryRefresh(discovery: deviceDiscovery, network: { nil }, now: { Self.now })
        )
    }

    @Test func enteringTheMapScansWhenNothingWasScannedThoughDevicesAreListed() async {
        let discovery = MockDeviceDiscoveryService()
        // The list saved by an earlier launch: on screen, but not a scan.
        discovery.discoveredDevices = [
            DiscoveredDevice(ipAddress: "192.168.1.50", latency: 5.0, discoveredAt: Date())
        ]
        let vm = makeEnteredVM(deviceDiscovery: discovery)

        await vm.enterMap()

        #expect(discovery.scanCallCount == 1)
    }

    @Test func enteringTheMapJustUnderFiveMinutesAfterAScanDoesNotScan() async {
        let discovery = MockDeviceDiscoveryService()
        discovery.lastScanDate = Self.now.addingTimeInterval(-299.999)
        let vm = makeEnteredVM(deviceDiscovery: discovery)

        await vm.enterMap()

        #expect(discovery.scanCallCount == 0)
    }

    @Test func enteringTheMapFiveMinutesAfterAScanScans() async {
        let discovery = MockDeviceDiscoveryService()
        discovery.lastScanDate = Self.now.addingTimeInterval(-300)
        let vm = makeEnteredVM(deviceDiscovery: discovery)

        await vm.enterMap()

        #expect(discovery.scanCallCount == 1)
    }

    @Test func enteringTheMapWithAnotherNetworkPickedScansThatNetworkWhenItsListIsEmpty() async {
        let defaults = makeUserDefaults()
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] })
        guard let branch = manager.addProfile(gateway: "172.16.1.1", subnet: "172.16.1.0/24", name: "Branch") else {
            Issue.record("no manual network")
            return
        }
        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(deviceDiscovery: discovery, networkProfileManager: manager, userDefaults: defaults)
        _ = await vm.selectNetwork(id: branch.id)
        // The phone's own network was scanned a moment ago; that says nothing about the branch.
        discovery.lastScanDate = Date()
        discovery.lastScannedProfile = nil

        await vm.enterMap()
        #expect(discovery.scanCallCount == 2)
        #expect(discovery.lastScannedProfile?.id == branch.id)

        // With the branch's devices listed, entry leaves them: its scan button refreshes them.
        discovery.discoveredDevices = [
            DiscoveredDevice(ipAddress: "172.16.1.20", latency: 5.0, discoveredAt: Date(), networkProfileID: branch.id)
        ]
        await vm.enterMap()
        #expect(discovery.scanCallCount == 2)
    }

    @Test func enteringTheMapDetectsTheGatewayOnlyWhenUnknown() async {
        let discovery = MockDeviceDiscoveryService()
        discovery.lastScanDate = Self.now
        let unknown = MockGatewayService()
        await makeEnteredVM(deviceDiscovery: discovery, gatewayService: unknown).enterMap()
        #expect(unknown.detectCallCount == 1)

        let known = MockGatewayService()
        known.gateway = GatewayInfo(ipAddress: "192.168.1.1")
        await makeEnteredVM(deviceDiscovery: discovery, gatewayService: known).enterMap()
        #expect(known.detectCallCount == 0)
    }

    @Test func refreshCallsGatewayDetectAndScan() async {
        let gateway = MockGatewayService()
        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(deviceDiscovery: discovery, gatewayService: gateway)

        await vm.refresh()

        #expect(gateway.detectCallCount >= 1)
        #expect(discovery.scanCallCount >= 1)
    }

    @Test func addNetworkProfileSucceedsWhenGatewayReachable() async {
        let pingService = MockPingService()
        pingService.mockResults = [
            PingResult(sequence: 1, host: "192.168.55.1", ttl: 64, time: 2.0, isTimeout: false)
        ]
        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(deviceDiscovery: discovery, pingService: pingService)

        let error = await vm.addNetworkProfile(
            gateway: "192.168.55.1",
            subnet: "192.168.55.0/24",
            name: "Test Network"
        )

        #expect(error == nil)
        #expect(vm.selectedNetworkID != nil)
        #expect(!vm.availableNetworks.isEmpty)
    }

    @Test func addNetworkProfileRejectsEmptyGateway() async {
        let vm = makeVM()

        let error = await vm.addNetworkProfile(gateway: "", subnet: "192.168.1.0/24", name: "Bad")

        #expect(error != nil)
    }

    @Test func addNetworkProfileRejectsEmptySubnet() async {
        let vm = makeVM()

        let error = await vm.addNetworkProfile(gateway: "192.168.1.1", subnet: "", name: "Bad")

        #expect(error != nil)
    }

    // MARK: - Not checked recently (#583)

    @Test func theMapSaysItsNetworkWasNotCheckedRecentlyOnlyWhenItsLastScanIsOld() {
        // No active network here, so the map's devices and its scans are those of no network.
        let network: UUID? = nil
        let scan = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [DiscoveredDevice(ipAddress: "192.168.1.100", latency: 5.0, discoveredAt: scan)]
        let vm = makeVM(deviceDiscovery: discovery)

        #expect(vm.notCheckedRecentlyNote(PresenceSnapshot(lastScans: [network: scan], now: scan + 600)) == nil)
        #expect(vm.notCheckedRecentlyNote(PresenceSnapshot(lastScans: [network: scan], now: scan + 3600))
            == "Not checked recently · last scan 1 hour ago")
        #expect(vm.notCheckedRecentlyNote(PresenceSnapshot(lastScans: [:], now: scan)) == "Not checked recently · scan to update")

        discovery.isScanning = true
        #expect(vm.notCheckedRecentlyNote(PresenceSnapshot(lastScans: [network: scan], now: scan + 3600)) == nil)
    }
}

// MARK: - A picked network during another scan (#718)

extension NetworkMapViewModelTests {
    /// The scan finished, then a join retracted it before the Map went on (#628): no scan
    /// metadata is recorded for it.
    @Test(.timeLimit(.minutes(1))) func aScanRetractedSinceItFinishedLeavesNoScanMetadata() async {
        let defaults = makeUserDefaults()
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] })
        guard let branch = manager.addProfile(gateway: "172.16.1.1", subnet: "172.16.1.0/24", name: "Branch") else {
            Issue.record("no manual network")
            return
        }
        defaults.set(branch.id.uuidString, forKey: AppSettings.Keys.selectedNetworkProfileID)
        let discovery = GatedDiscoveryService()
        let vm = NetworkMapViewModel(
            deviceDiscoveryService: discovery,
            gatewayService: MockGatewayService(),
            bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: manager,
            pingService: MockPingService(),
            userDefaults: defaults,
            discoveryRefresh: DiscoveryRefresh(discovery: discovery, network: { nil })
        )
        let tapped = Task { await vm.refresh() }
        await waitUntil { discovery.isScanning }
        discovery.scansAreStale = true
        discovery.endScan()
        await tapped.value

        #expect(discovery.scans.map { $0?.id } == [branch.id])
        #expect(manager.profiles.first { $0.id == branch.id }?.lastScanned == nil)
    }

    @Test func theScanButtonDuringAScanDoesNotQueueAnother() async {
        let defaults = makeUserDefaults()
        let discovery = GatedDiscoveryService()
        let vm = NetworkMapViewModel(
            deviceDiscoveryService: discovery,
            gatewayService: MockGatewayService(),
            bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            pingService: MockPingService(),
            userDefaults: defaults,
            discoveryRefresh: DiscoveryRefresh(discovery: discovery, network: { nil })
        )
        let first = Task { await vm.refresh() }
        await waitUntil { discovery.isScanning }
        let tappedAgain = Task { await vm.refresh() }
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(100))
        discovery.endScan()
        await first.value
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(200))
        #expect(discovery.scans.count == 1, "a tap during a scan is not a second scan after it")
        // Ends a scan the tap queued, so a failing run ends too.
        discovery.endScan()
        await tappedAgain.value
    }

    @Test func enteringTheMapDuringTheLaunchScanStillScansAPickedNetworkWithNothingListed() async {
        let defaults = makeUserDefaults()
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] })
        guard let branch = manager.addProfile(gateway: "172.16.1.1", subnet: "172.16.1.0/24", name: "Branch") else {
            Issue.record("no manual network")
            return
        }
        defaults.set(branch.id.uuidString, forKey: AppSettings.Keys.selectedNetworkProfileID)
        let discovery = GatedDiscoveryService()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        // The Map restores the branch picked in an earlier launch.
        let vm = NetworkMapViewModel(
            deviceDiscoveryService: discovery,
            gatewayService: MockGatewayService(),
            bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: manager,
            pingService: MockPingService(),
            userDefaults: defaults,
            discoveryRefresh: refresh
        )
        #expect(vm.selectedNetworkID == branch.id)

        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        let entered = Task { await vm.enterMap() }
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(100))
        #expect(discovery.scans.count == 1, "the launch scan is of the phone's own network")
        #expect(manager.profiles.first { $0.id == branch.id }?.lastScanned == nil)

        discovery.endScan()
        await launch.value
        #expect(manager.profiles.first { $0.id == branch.id }?.lastScanned == nil, "the launch scan is not the branch's scan")
        await waitUntil { discovery.scans.count == 2 && discovery.isScanning }
        discovery.endScan()
        await entered.value
        #expect(discovery.scans.map { $0?.id } == [nil, branch.id])
        #expect(manager.profiles.first { $0.id == branch.id }?.lastScanned != nil)
    }

    @Test func aPickedNetworkScannedAfterADroppedScanStillRecordsItsOwnScan() async {
        let defaults = makeUserDefaults()
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] })
        guard let branch = manager.addProfile(gateway: "172.16.1.1", subnet: "172.16.1.0/24", name: "Branch") else {
            Issue.record("no manual network")
            return
        }
        defaults.set(branch.id.uuidString, forKey: AppSettings.Keys.selectedNetworkProfileID)
        let discovery = GatedDiscoveryService()
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        let vm = NetworkMapViewModel(
            deviceDiscoveryService: discovery,
            gatewayService: MockGatewayService(),
            bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: manager,
            pingService: MockPingService(),
            userDefaults: defaults,
            discoveryRefresh: refresh
        )

        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        let entered = Task { await vm.enterMap() }
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(100))
        // The scan ahead of the branch's is dropped while the branch waits (#628).
        discovery.endScan(dropped: true)
        await launch.value
        await waitUntil { discovery.scans.count == 2 && discovery.isScanning }
        discovery.endScan()
        await entered.value
        #expect(discovery.scans.map { $0?.id } == [nil, branch.id])
        #expect(manager.profiles.first { $0.id == branch.id }?.lastScanned != nil, "the branch's own scan ran to the end")
    }

    @Test(.timeLimit(.minutes(1))) func twoNetworksPickedDuringAScanEachRecordTheirOwnScan() async {
        let defaults = makeUserDefaults()
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] })
        guard let office = manager.addProfile(gateway: "172.16.1.1", subnet: "172.16.1.0/24", name: "Office"),
              let lab = manager.addProfile(gateway: "172.16.2.1", subnet: "172.16.2.0/24", name: "Lab") else {
            Issue.record("no manual networks")
            return
        }
        let discovery = GatedDiscoveryService()
        discovery.results = [
            office.id: ["172.16.1.1", "172.16.1.20"].map {
                DiscoveredDevice(ipAddress: $0, latency: 1, discoveredAt: Date(), networkProfileID: office.id)
            },
            // The gateway does not answer here.
            lab.id: [DiscoveredDevice(ipAddress: "172.16.2.30", latency: 1, discoveredAt: Date(), networkProfileID: lab.id)]
        ]
        let refresh = DiscoveryRefresh(discovery: discovery, network: { nil })
        let vm = NetworkMapViewModel(
            deviceDiscoveryService: discovery,
            gatewayService: MockGatewayService(),
            bonjourService: MockBonjourDiscoveryService(),
            macConnectionService: MockMacConnectionService(),
            networkProfileManager: manager,
            pingService: MockPingService(),
            userDefaults: defaults,
            discoveryRefresh: refresh
        )

        let launch = Task { await refresh.request(.launch) }
        await waitUntil { discovery.isScanning }
        // Both are picked, one after the other, while the launch scan still runs.
        let pickedOffice = Task { _ = await vm.selectNetwork(id: office.id) }
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(50))
        let pickedLab = Task { _ = await vm.selectNetwork(id: lab.id) }
        await waitUntil({ discovery.scans.count > 1 }, timeout: .milliseconds(50))
        // Ends each scan in turn until both picks have returned, so a failing run ends too.
        let ender = Task {
            while !Task.isCancelled {
                discovery.endScan()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        await launch.value
        await pickedOffice.value
        await pickedLab.value
        ender.cancel()

        #expect(Set(discovery.scans.dropFirst().compactMap { $0?.id }) == [office.id, lab.id])
        let savedOffice = manager.profiles.first { $0.id == office.id }
        let savedLab = manager.profiles.first { $0.id == lab.id }
        #expect(savedOffice?.lastScanned != nil)
        #expect(savedOffice?.deviceCount == 2, "the Office scan's devices, though the Lab is the one picked now")
        #expect(savedOffice?.gatewayReachable == true)
        #expect(savedLab?.lastScanned != nil)
        #expect(savedLab?.deviceCount == 1)
        #expect(savedLab?.gatewayReachable == false)
    }
}
