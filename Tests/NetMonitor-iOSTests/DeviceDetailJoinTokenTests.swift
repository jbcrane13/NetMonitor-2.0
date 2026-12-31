import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import Testing
@testable import NetMonitor_iOS

/// #628: device detail writes rows only from a device the current scan lists, under a token still
/// current, and probes save only under the token of the observation that placed the device.
extension DeviceDetailViewModelTests {
    @Test(arguments: [true, false])
    func retryingAStaleDeviceDismissesOnlyAfterANewScan(stopped: Bool) async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let join = NetworkJoinClock.forTests
        let network = UUID()
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [
            Self.scanned("192.0.2.99", mac: "02:00:00:07:20:99", vendor: "Example Maker", network: network)
        ]
        discovery.discoveredDevicesToken = join.token(for: network)
        join.noteResume()
        let previousScan = Date(timeIntervalSinceReferenceDate: 100)
        discovery.lastScanDate = previousScan
        discovery.duringProfileScan = { [weak discovery] in
            if stopped {
                discovery?.isScanning = true
                discovery?.stopScan()
            } else {
                discovery?.lastScanDate = previousScan.addingTimeInterval(1)
            }
        }
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)
        viewModel.loadDevice(ipAddress: "192.0.2.99", networkID: network, context: context)

        #expect(viewModel.error == DeviceDetailViewModel.interruptedScanMessage)
        let shouldDismiss = await viewModel.scanAgain()

        #expect(shouldDismiss == !stopped)
        #expect(discovery.scanCallCount == 1)
        #expect(viewModel.device == nil)
        #expect(viewModel.probeAddress == nil)
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).isEmpty)
    }

    /// #628: ports measured while the path changed may be another network's device, so they
    /// aren't saved; after the device is listed again by a current scan, they are.
    @Test func portsFoundAcrossAPathUpdateAreNotSaved() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let join = NetworkJoinClock.forTests
        let portScanner = MockPortScannerService()
        portScanner.mockResults = [PortScanResult(port: 22, state: .open)]
        let generation = join.generation
        portScanner.duringScan = { generation.advance() }
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevicesToken = join.token(for: nil)
        let viewModel = makeViewModel(portScanner: portScanner, deviceDiscoveryService: discovery, joinClock: join)
        openListed(viewModel, in: discovery, ip: "192.168.1.20", mac: "AA:BB", context: context)

        await viewModel.scanPorts()
        #expect(viewModel.device?.openPorts == nil)

        portScanner.duringScan = nil
        discovery.discoveredDevicesToken = join.token(for: nil)
        viewModel.loadDevice(ipAddress: "192.168.1.20", context: context)
        await viewModel.scanPorts()
        #expect(viewModel.device?.openPorts == [22])
    }

    /// #628 (lead review on #633): a scan started on network A, then a path change. Opening a device
    /// from its list inserts nothing and changes no saved row; the user is told to scan again. A
    /// saved device it names opens read-only, and a user edit to it still saves.
    @Test func aScanInvalidatedByAPathChangeWritesNothingFromDetailButEditsSave() throws {
        let schema = Schema([LocalDevice.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        HostedPageStores.keep(container)
        let context = container.mainContext
        let network = UUID()
        let saved = LocalDevice(ipAddress: "192.168.1.30", macAddress: "", hostname: "nas", networkProfileID: network)
        context.insert(saved)
        try context.save()
        let join = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [
            Self.scanned("192.168.1.30", mac: "00:1B:A9:00:00:30", vendor: "Brother", network: network),
            Self.scanned("192.168.1.31", mac: "00:1B:A9:00:00:31", vendor: "Brother", network: network)
        ]
        discovery.discoveredDevicesToken = join.token(for: network)
        join.noteResume()
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)

        viewModel.loadDevice(ipAddress: "192.168.1.31", networkID: network, context: context)
        #expect(viewModel.device == nil)
        #expect(viewModel.error == DeviceDetailViewModel.interruptedScanMessage)
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).count == 1)

        viewModel.loadDevice(ipAddress: "192.168.1.30", networkID: network, context: context)
        #expect(viewModel.device?.id == saved.id)
        #expect(saved.macAddress.isEmpty)
        #expect(saved.vendor == nil)

        // A user edit is never blocked.
        viewModel.device?.customName = "Backup NAS"
        viewModel.saveContext()
        let fresh = ModelContext(container)
        #expect(try fresh.fetch(FetchDescriptor<LocalDevice>()).first?.customName == "Backup NAS")
    }

    /// #628 (lead verification on #633): a scan on A, then a path change (same-subnet B). Opening the
    /// device writes no hostname, port or service to A's row: the probes' address comes from a saved
    /// row, not a current observation.
    @Test func probesOfADeviceOpenedAfterAPathChangeWriteNothing() async throws {
        let schema = Schema([LocalDevice.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        HostedPageStores.keep(container)
        let context = container.mainContext
        let network = UUID()
        let saved = LocalDevice(ipAddress: "192.168.1.30", macAddress: "", hostname: "nas", networkProfileID: network)
        context.insert(saved)
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [Self.scanned("192.168.1.30", mac: "00:1B:A9:00:00:30", vendor: "Brother", network: network)]
        discovery.discoveredDevicesToken = join.token(for: network)
        join.noteResume()
        let ports = MockPortScannerService()
        ports.mockResults = [PortScanResult(port: 22, state: .open)]
        let viewModel = makeViewModel(
            nameResolver: MockDeviceNameResolver(hostname: "other-site.local"), portScanner: ports, deviceDiscoveryService: discovery,
            joinClock: join
        )

        viewModel.loadDevice(ipAddress: "192.168.1.30", networkID: network, context: context)
        await viewModel.enrichDevice(bonjourServices: [])
        await viewModel.scanPorts()
        #expect(saved.resolvedHostname == nil)
        #expect(saved.openPorts == nil)
    }

    /// Opened while the scan was current, then the path changed: a probe started now measures
    /// wherever that address is now, so its result isn't saved either.
    @Test func probesAfterAPathChangeWriteNothingToARowOpenedBefore() async throws {
        let schema = Schema([LocalDevice.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        HostedPageStores.keep(container)
        let context = container.mainContext
        let network = UUID()
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [Self.scanned("192.168.1.31", mac: "00:1B:A9:00:00:31", vendor: "Brother", network: network)]
        discovery.discoveredDevicesToken = join.token(for: network)
        let ports = MockPortScannerService()
        ports.mockResults = [PortScanResult(port: 22, state: .open)]
        let viewModel = makeViewModel(portScanner: ports, deviceDiscoveryService: discovery, joinClock: join)
        viewModel.loadDevice(ipAddress: "192.168.1.31", networkID: network, context: context)
        let row = try #require(viewModel.device)

        join.noteResume()
        await viewModel.scanPorts()
        #expect(row.openPorts == nil)
    }

    /// #628 (lead verification on #633): the dashboard shows manual network M's cache while a local
    /// scan is current. Tapping an entry the current scan didn't list inserts or moves nothing.
    @Test func anEntryFromAnotherNetworksCacheMakesNoRow() throws {
        let schema = Schema([LocalDevice.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        HostedPageStores.keep(container)
        let context = container.mainContext
        let local = UUID()
        let manual = UUID()
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [Self.scanned("192.168.1.31", mac: "00:1B:A9:00:00:31", vendor: "Brother", network: local)]
        discovery.discoveredDevicesToken = join.token(for: local)
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)

        viewModel.loadDevice(ipAddress: "10.9.0.40", networkID: manual, macAddress: "00:1B:A9:00:00:40", context: context)
        #expect(viewModel.device == nil)
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).isEmpty)
    }

    /// #628 (lead verification on #633): a list with no token fails closed.
    @Test func aListWithNoTokenMakesNoRow() throws {
        let schema = Schema([LocalDevice.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        HostedPageStores.keep(container)
        let context = container.mainContext
        let network = UUID()
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [Self.scanned("192.168.1.31", mac: "00:1B:A9:00:00:31", vendor: "Brother", network: network)]
        discovery.discoveredDevicesToken = nil
        let viewModel = makeViewModel(deviceDiscoveryService: discovery)

        viewModel.loadDevice(ipAddress: "192.168.1.31", networkID: network, context: context)
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).isEmpty)
    }

    /// The same list while its token is current: detail makes and fills the row as before.
    @Test func aCurrentScanStillMakesTheRow() throws {
        let schema = Schema([LocalDevice.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        HostedPageStores.keep(container)
        let context = container.mainContext
        let network = UUID()
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [Self.scanned("192.168.1.31", mac: "00:1B:A9:00:00:31", vendor: "Brother", network: network)]
        discovery.discoveredDevicesToken = join.token(for: network)
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)

        viewModel.loadDevice(ipAddress: "192.168.1.31", networkID: network, context: context)
        #expect(viewModel.device?.vendor == "Brother")
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).count == 1)
    }

    /// Stop-time review on #633: a cached entry (listed, but it didn't answer this scan; its address
    /// is an old one) is published under the current scan's token. It makes, moves or probes nothing.
    @Test func aCachedEntryInTheCurrentScanMakesNoRowAndIsNotProbed() throws {
        let schema = Schema([LocalDevice.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        HostedPageStores.keep(container)
        let context = container.mainContext
        let network = UUID()
        let saved = LocalDevice(ipAddress: "192.168.1.30", macAddress: "", hostname: "nas", networkProfileID: network)
        context.insert(saved)
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [
            DiscoveredDevice(
                ipAddress: "192.168.1.30", hostname: nil, vendor: "Brother", macAddress: "00:1B:A9:00:00:30", latency: nil,
                discoveredAt: Date(), source: .local, networkProfileID: network, isCached: true
            ),
            DiscoveredDevice(
                ipAddress: "192.168.1.31", hostname: nil, vendor: "Brother", macAddress: "00:1B:A9:00:00:31", latency: nil,
                discoveredAt: Date(), source: .local, networkProfileID: network, isCached: true
            )
        ]
        discovery.discoveredDevicesToken = join.token(for: network)
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)

        viewModel.loadDevice(ipAddress: "192.168.1.31", networkID: network, context: context)
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).count == 1)

        viewModel.loadDevice(ipAddress: "192.168.1.30", networkID: network, context: context)
        #expect(viewModel.device?.id == saved.id)
        #expect(saved.vendor == nil)
        #expect(saved.macAddress.isEmpty)
        #expect(viewModel.probeAddress == nil)
    }

    static func scanned(_ ip: String, mac: String, vendor: String, network: UUID) -> DiscoveredDevice {
        DiscoveredDevice(
            ipAddress: ip, hostname: nil, vendor: vendor, macAddress: mac, latency: 3, discoveredAt: Date(), source: .local,
            networkProfileID: network
        )
    }
}

/// #720: which listed entries open "Device Not Found", and what the user is told.
extension DeviceDetailViewModelTests {
    /// A cached Map entry (listed, didn't answer) with no saved row, under a current token: nothing
    /// changed on the network, so "the network changed" is the wrong explanation.
    @Test func cachedEntryWithoutRowUnderCurrentTokenIsNotANetworkChange() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let network = UUID()
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [DiscoveredDevice(
            ipAddress: "192.168.1.31", hostname: nil, vendor: "Apple", macAddress: "AA:BB:CC:00:00:31", latency: nil,
            discoveredAt: Date(), source: .local, networkProfileID: network, isCached: true
        )]
        discovery.discoveredDevicesToken = join.token(for: network)
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)

        viewModel.loadDevice(ipAddress: "192.168.1.31", networkID: network, macAddress: "AA:BB:CC:00:00:31", context: context)
        #expect(join.isCurrent(discovery.discoveredDevicesToken))
        #expect(viewModel.device == nil)
        // The literal pins the wording the user reads.
        #expect(viewModel.error == "This device didn't answer the latest scan and has no saved details yet. Scan again to open it.")
    }

    /// A row saved before rows had a network (the Devices list shows it: `SavedDeviceList` keeps
    /// network-less rows) opens from the Map while the list is current. After one path update it
    /// must still open, read-only, by its real MAC.
    @Test func networklessRowStillOpensByMACAfterAPathUpdate() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let network = UUID()
        let legacy = LocalDevice(ipAddress: "192.168.1.40", macAddress: "AA:BB:CC:00:00:40", hostname: "mini", networkProfileID: nil)
        context.insert(legacy)
        try context.save()
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [Self.scanned("192.168.1.40", mac: "AA:BB:CC:00:00:40", vendor: "Apple", network: network)]
        discovery.discoveredDevicesToken = join.token(for: network)
        join.generation.advance()
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)

        viewModel.loadDevice(ipAddress: "192.168.1.40", networkID: network, macAddress: "AA:BB:CC:00:00:40", context: context)
        #expect(viewModel.device?.id == legacy.id)
        #expect(viewModel.error == nil)
        // Read-only: the stale list adopts nothing.
        #expect(legacy.networkProfileID == nil)
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).count == 1)
    }

    /// The same network-less row matched only by address (no MAC) stays closed under a stale list:
    /// another network may use that address.
    @Test func networklessRowWithoutMACStaysClosedAfterAPathUpdate() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let network = UUID()
        context.insert(LocalDevice(ipAddress: "192.168.1.41", macAddress: "", hostname: "nas", networkProfileID: nil))
        try context.save()
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [Self.scanned("192.168.1.41", mac: "AA:BB:CC:00:00:41", vendor: "Synology", network: network)]
        discovery.discoveredDevicesToken = join.token(for: network)
        join.generation.advance()
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)

        viewModel.loadDevice(ipAddress: "192.168.1.41", networkID: network, macAddress: "AA:BB:CC:00:00:41", context: context)
        #expect(viewModel.device == nil)
        #expect(viewModel.error == DeviceDetailViewModel.interruptedScanMessage)
    }

    /// Two network-less rows with one real MAC (written in different case) are two saved records
    /// with their own notes: which one the user means is unknown, so neither opens, whichever was
    /// saved first (#737 review).
    @Test(arguments: [false, true])
    func twoNetworklessRowsWithOneMACStayClosedAfterAPathUpdate(reversed: Bool) throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let network = UUID()
        let upper = LocalDevice(ipAddress: "192.168.1.40", macAddress: "AA:BB:CC:00:00:40", hostname: "mini", networkProfileID: nil)
        upper.notes = "Office"
        let lower = LocalDevice(ipAddress: "192.168.1.44", macAddress: "aa:bb:cc:00:00:40", hostname: "mini-old", networkProfileID: nil)
        lower.notes = "Garage"
        for row in reversed ? [lower, upper] : [upper, lower] {
            context.insert(row)
            try context.save()
        }
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [Self.scanned("192.168.1.40", mac: "AA:BB:CC:00:00:40", vendor: "Apple", network: network)]
        discovery.discoveredDevicesToken = join.token(for: network)
        join.generation.advance()
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)

        viewModel.loadDevice(ipAddress: "192.168.1.40", networkID: network, macAddress: "AA:BB:CC:00:00:40", context: context)
        #expect(viewModel.device == nil)
        #expect(viewModel.error == DeviceDetailViewModel.interruptedScanMessage)
    }

    /// Control: the same network-less row opens from the Map while the list is current (detail
    /// adopts it into the network, as before).
    @Test func networklessRowOpensWhileTheListIsCurrent() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let network = UUID()
        let legacy = LocalDevice(ipAddress: "192.168.1.40", macAddress: "AA:BB:CC:00:00:40", hostname: "mini", networkProfileID: nil)
        context.insert(legacy)
        try context.save()
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [Self.scanned("192.168.1.40", mac: "AA:BB:CC:00:00:40", vendor: "Apple", network: network)]
        discovery.discoveredDevicesToken = join.token(for: network)
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)

        viewModel.loadDevice(ipAddress: "192.168.1.40", networkID: network, macAddress: "AA:BB:CC:00:00:40", context: context)
        #expect(viewModel.device?.id == legacy.id)
    }

    /// Cold launch or widget entry: the Map draws the disk cache while the service's live list is
    /// still empty, so detail finds no live entry. A device with a saved row opens by MAC even at
    /// a changed address; one without a row is not a network change either.
    @Test func coldLaunchEntryFromTheDiskCache() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let network = UUID()
        let saved = LocalDevice(ipAddress: "192.168.1.50", macAddress: "AA:BB:CC:00:00:50", hostname: "mini", networkProfileID: network)
        context.insert(saved)
        try context.save()
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = []
        discovery.discoveredDevicesToken = .unverified
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)

        viewModel.loadDevice(ipAddress: "192.168.1.57", networkID: network, macAddress: "AA:BB:CC:00:00:50", context: context)
        #expect(viewModel.device?.id == saved.id)

        let other = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)
        other.loadDevice(ipAddress: "192.168.1.58", networkID: network, macAddress: "AA:BB:CC:00:00:58", context: context)
        #expect(other.device == nil)
        #expect(other.error == "This device didn't answer the latest scan and has no saved details yet. Scan again to open it.")
    }

    /// Control: a found entry (no saved row) under a stale list keeps the scan-again message.
    @Test func foundEntryAfterAPathUpdateKeepsTheScanAgainMessage() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let network = UUID()
        let join = NetworkJoinClock.forTests
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [Self.scanned("192.168.1.42", mac: "AA:BB:CC:00:00:42", vendor: "Apple", network: network)]
        discovery.discoveredDevicesToken = join.token(for: network)
        join.generation.advance()
        let viewModel = makeViewModel(deviceDiscoveryService: discovery, joinClock: join)

        viewModel.loadDevice(ipAddress: "192.168.1.42", networkID: network, macAddress: "AA:BB:CC:00:00:42", context: context)
        #expect(viewModel.device == nil)
        #expect(viewModel.error == DeviceDetailViewModel.interruptedScanMessage)
    }
}
