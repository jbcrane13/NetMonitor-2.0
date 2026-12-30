import Foundation
import SwiftData
import Testing
@testable import NetMonitor_iOS
import NetMonitorCore
import NetworkScanKit

@MainActor
struct DeviceDetailViewModelTests {
    /// Opens `ip` as the current scan lists it: since #628, only then does detail make, fill or probe
    /// a row.
    func openListed(_ viewModel: DeviceDetailViewModel, in discovery: MockDeviceDiscoveryService, ip: String, mac: String, context: ModelContext) {
        discovery.discoveredDevices.append(DiscoveredDevice(
            ipAddress: ip, hostname: nil, vendor: nil, macAddress: mac.isEmpty ? nil : mac, latency: 3, discoveredAt: Date(), source: .local
        ))
        viewModel.loadDevice(ipAddress: ip, context: context)
    }

    /// #1058: without `UITEST_FAKE_DEVICES`, a device's page uses the real name lookup.
    @Test func theUITestNameLookupIsOffByDefault() {
        #expect(UITestBootstrap.nameResolver == nil)
    }

    @Test func loadDeviceCreatesRecordForAListedDevice() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container

        let discovery = MockDeviceDiscoveryService()
        let viewModel = makeViewModel(deviceDiscoveryService: discovery)
        openListed(viewModel, in: discovery, ip: "192.168.1.50", mac: "", context: context)

        #expect(viewModel.device != nil)
        #expect(viewModel.device?.ipAddress == "192.168.1.50")

        let descriptor = FetchDescriptor<LocalDevice>(
            predicate: #Predicate { $0.ipAddress == "192.168.1.50" }
        )
        let fetched = try context.fetch(descriptor)
        #expect(fetched.count == 1)
    }

    /// #426: a fresh detail row used to lose the scan's maker, MAC and name, so the header
    /// showed no manufacturer.
    @Test func loadDeviceFillsMakerMACAndNameFromLatestScan() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }

        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [
            DiscoveredDevice(
                ipAddress: "192.168.1.80", hostname: nil, vendor: nil, macAddress: "AA:BB:CC:00:11:22",
                latency: nil, discoveredAt: Date(), source: .local,
                identity: DeviceIdentity(
                    maker: IdentityValue("Samsung", source: .upnp),
                    model: IdentityValue("Q80", source: .upnp),
                    friendlyName: IdentityValue("Living Room TV", source: .upnp)
                )
            ),
            DiscoveredDevice(
                ipAddress: "192.168.1.81", hostname: "Studio", vendor: "Apple", macAddress: nil,
                latency: nil, discoveredAt: Date(), source: .bonjour,
                identity: DeviceIdentity(model: IdentityValue("Mac16,10", source: .bonjour))
            )
        ]
        let viewModel = makeViewModel(deviceDiscoveryService: discovery)

        viewModel.loadDevice(ipAddress: "192.168.1.80", context: context)
        #expect(viewModel.device?.identity.maker == IdentityValue("Samsung", source: .upnp))
        #expect(viewModel.device?.maker == "Samsung")
        #expect(viewModel.device?.macAddress == "AA:BB:CC:00:11:22")
        // The friendly name is kept apart from the hostname, and names the device (ADR-022).
        #expect(viewModel.device?.hostname == nil)
        #expect(viewModel.device?.displayName == "Living Room TV")

        viewModel.loadDevice(ipAddress: "192.168.1.81", context: context)
        #expect(viewModel.device?.maker == "Apple")
        #expect(viewModel.device?.vendor == "Apple")
        #expect(viewModel.device?.hostname == "Studio")
        #expect(viewModel.device?.macAddress.isEmpty == true)
    }

    @Test func loadDeviceTakesModelFromLatestScan() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container

        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [
            DiscoveredDevice(
                ipAddress: "192.168.1.70", hostname: "Studio", vendor: nil, macAddress: nil,
                latency: nil, discoveredAt: Date(), source: .bonjour,
                identity: DeviceIdentity(model: IdentityValue("Mac16,10", source: .bonjour))
            ),
            DiscoveredDevice(
                ipAddress: "192.168.1.71", hostname: nil, vendor: nil, macAddress: nil,
                latency: nil, discoveredAt: Date(), source: .local
            )
        ]
        let viewModel = makeViewModel(deviceDiscoveryService: discovery)

        viewModel.loadDevice(ipAddress: "192.168.1.70", context: context)
        #expect(viewModel.device?.modelName == "Mac16,10")

        viewModel.loadDevice(ipAddress: "192.168.1.71", context: context)
        #expect(viewModel.device?.modelName == nil)
    }

    @Test func loadDeviceReusesExistingDevice() throws {
        let (container, context) = try makeInMemoryStore()
        _ = container

        let existing = LocalDevice(
            ipAddress: "192.168.1.60",
            macAddress: "AA:BB:CC:DD:EE:FF"
        )
        context.insert(existing)
        try context.save()

        let viewModel = makeViewModel()
        viewModel.loadDevice(ipAddress: "192.168.1.60", context: context)

        #expect(viewModel.device?.id == existing.id)
    }

    @Test func enrichDeviceSetsMACPrefixMakerAndResolvedHostname() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let macLookup = MockMACVendorLookupService(vendor: "Acme Networking")
        let nameResolver = MockDeviceNameResolver(hostname: "router.local")
        let discovery = MockDeviceDiscoveryService()
        let viewModel = makeViewModel(
            macLookupService: macLookup,
            nameResolver: nameResolver,
            deviceDiscoveryService: discovery
        )

        openListed(viewModel, in: discovery, ip: "192.168.1.1", mac: "00:11:22:33:44:55", context: context)

        await viewModel.enrichDevice(bonjourServices: [])

        #expect(viewModel.device?.vendor == "Acme Networking")
        #expect(viewModel.device?.maker == "Acme Networking")
        #expect(viewModel.device?.resolvedHostname == "router.local")
        #expect(macLookup.lookupCallCount == 1)
        #expect(nameResolver.resolveCallCount == 1)
        #expect(viewModel.isLoading == false)
    }

    @Test func enrichDeviceSkipsManufacturerLookupForEmptyMAC() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let macLookup = MockMACVendorLookupService(vendor: "ShouldNotBeUsed")
        let nameResolver = MockDeviceNameResolver(hostname: "host.local")
        let discovery = MockDeviceDiscoveryService()
        let viewModel = makeViewModel(
            macLookupService: macLookup,
            nameResolver: nameResolver,
            deviceDiscoveryService: discovery
        )

        openListed(viewModel, in: discovery, ip: "192.168.1.10", mac: "", context: context)

        await viewModel.enrichDevice(bonjourServices: [])

        #expect(viewModel.device?.vendor == nil)
        #expect(viewModel.device?.resolvedHostname == "host.local")
        #expect(macLookup.lookupCallCount == 0)
        #expect(nameResolver.resolveCallCount == 1)
    }

    @Test func scanPortsStoresOnlyOpenPortsSorted() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let discovery = MockDeviceDiscoveryService()
        let portScanner = MockPortScannerService()
        portScanner.mockResults = [
            PortScanResult(port: 443, state: .closed),
            PortScanResult(port: 8080, state: .open),
            PortScanResult(port: 22, state: .open),
            PortScanResult(port: 53, state: .closed),
            PortScanResult(port: 80, state: .open)
        ]

        let viewModel = makeViewModel(portScanner: portScanner, deviceDiscoveryService: discovery)
        openListed(viewModel, in: discovery, ip: "192.168.1.20", mac: "AA:BB", context: context)

        await viewModel.scanPorts()

        #expect(viewModel.device?.openPorts == [22, 80, 8080])
        #expect(viewModel.isScanning == false)
    }

    /// PR #578 review: the refusal for a target with no known open port sends the user here, so
    /// the scan must probe ports like a printer's 9100 or it can never find one.
    @Test func scanPortsProbesEveryDeviceTypeRulePortAndSavesAPrinterPort() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let portScanner = MockPortScannerService()
        portScanner.mockResults = [PortScanResult(port: 9100, state: .open)]
        let discovery = MockDeviceDiscoveryService()
        let viewModel = makeViewModel(portScanner: portScanner, deviceDiscoveryService: discovery)
        openListed(viewModel, in: discovery, ip: "192.168.1.30", mac: "AA:BB", context: context)

        await viewModel.scanPorts()

        #expect(DeviceTypeInferenceService.rulePorts.isSubset(of: portScanner.scannedPorts))
        #expect(viewModel.device?.openPorts == [9100])
    }

    @Test func discoverServicesStoresOnlyUniqueServicesForMatchingDeviceIP() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let discovery = MockDeviceDiscoveryService()
        let bonjour = MockBonjourDiscoveryService()
        bonjour.mockStreamServices = [
            BonjourService(
                name: "Office Printer",
                type: "_ipp._tcp",
                addresses: ["192.168.1.88"]
            ),
            BonjourService(
                name: "Office Printer",
                type: "_ipp._tcp",
                addresses: ["192.168.1.88"]
            ),
            BonjourService(
                name: "Wrong Device",
                type: "_http._tcp",
                addresses: ["192.168.1.99"]
            ),
            BonjourService(
                name: "Camera",
                type: "_rtsp._tcp",
                hostName: "192.168.1.88"
            )
        ]

        let viewModel = makeViewModel(bonjourService: bonjour, deviceDiscoveryService: discovery)
        openListed(viewModel, in: discovery, ip: "192.168.1.88", mac: "AA:BB", context: context)

        await viewModel.discoverServices()

        let discovered = Set(viewModel.device?.discoveredServices ?? [])
        #expect(discovered == Set(["Office Printer (_ipp._tcp)", "Camera (_rtsp._tcp)"]))
        #expect(viewModel.device?.discoveredServices?.count == 2)
        #expect(viewModel.isDiscovering == false)
    }

    /// #886: the services are read once the browsers are up, and not at all if cancelled first.
    @Test(arguments: [false, true])
    func discoverServicesWaitsForTheBrowsers(cancelled: Bool) async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let discovery = MockDeviceDiscoveryService()
        let bonjour = MockBonjourDiscoveryService()
        bonjour.holdsStart = true
        bonjour.mockStreamServices = [BonjourService(name: "Camera", type: "_rtsp._tcp", hostName: "192.168.1.88")]
        let viewModel = makeViewModel(bonjourService: bonjour, deviceDiscoveryService: discovery)
        openListed(viewModel, in: discovery, ip: "192.168.1.88", mac: "AA:BB", context: context)

        let search = Task { await viewModel.discoverServices() }
        await waitUntil({ !bonjour.startWaiters.isEmpty }, timeout: .seconds(5))
        #expect(bonjour.startWaiters.count == 1)
        #expect(viewModel.device?.discoveredServices == nil, "read before the browsers were up")

        if cancelled {
            search.cancel()
        }
        bonjour.finishStart()
        await search.value

        #expect(viewModel.device?.discoveredServices == (cancelled ? nil : ["Camera (_rtsp._tcp)"]))
        // Without a cancel, the finished search's timeout task also stops the browse, at its own pace.
        if cancelled {
            #expect(bonjour.stopCallCount == 1)
        }
        #expect(!viewModel.isDiscovering)
    }

    /// #886: a browse that never came up keeps the saved services; one that found nothing clears them.
    @Test(arguments: [false, true])
    func savedServicesGoOnlyWhenTheBrowseCameUp(cameUp: Bool) async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let discovery = MockDeviceDiscoveryService()
        let bonjour = MockBonjourDiscoveryService()
        bonjour.startSucceeds = cameUp
        // A start past the cap can still report a moment later, maybe only some of the services.
        if !cameUp {
            bonjour.mockStreamServices = [BonjourService(name: "Late Printer", type: "_ipp._tcp", addresses: ["192.168.1.88"])]
        }
        let viewModel = makeViewModel(bonjourService: bonjour, deviceDiscoveryService: discovery)
        openListed(viewModel, in: discovery, ip: "192.168.1.88", mac: "AA:BB", context: context)
        viewModel.device?.discoveredServices = ["Camera (_rtsp._tcp)"]

        await viewModel.discoverServices()

        #expect(viewModel.device?.discoveredServices == (cameUp ? [] : ["Camera (_rtsp._tcp)"]))
    }

    @Test func enrichDeviceWithNilDeviceDoesNothing() async {
        let macLookup = MockMACVendorLookupService(vendor: "ShouldNotBeUsed")
        let viewModel = makeViewModel(macLookupService: macLookup)
        // device is nil — no-op

        await viewModel.enrichDevice(bonjourServices: [])

        #expect(viewModel.isLoading == false)
        #expect(macLookup.lookupCallCount == 0)
    }

    @Test func enrichDeviceSkipsVendorLookupWhenAlreadySet() async {
        let macLookup = MockMACVendorLookupService(vendor: "ShouldNotBeUsed")
        let viewModel = makeViewModel(macLookupService: macLookup)
        viewModel.device = LocalDevice(
            ipAddress: "192.168.1.1",
            macAddress: "AA:BB:CC:DD:EE:FF",
            vendor: "Apple"
        )

        await viewModel.enrichDevice(bonjourServices: [])

        #expect(macLookup.lookupCallCount == 0)
        #expect(viewModel.device?.vendor == "Apple")
    }

    @Test func enrichDeviceSkipsHostnameWhenAlreadySet() async {
        let nameResolver = MockDeviceNameResolver(hostname: "should.not.appear")
        let viewModel = makeViewModel(nameResolver: nameResolver)
        viewModel.device = LocalDevice(
            ipAddress: "192.168.1.2",
            macAddress: "",
            resolvedHostname: "already.set.local"
        )

        await viewModel.enrichDevice(bonjourServices: [])

        #expect(nameResolver.resolveCallCount == 0)
        #expect(viewModel.device?.resolvedHostname == "already.set.local")
    }

    @Test func scanPortsWithNilDeviceDoesNothing() async {
        let viewModel = makeViewModel()
        // device is nil

        await viewModel.scanPorts()

        #expect(viewModel.isScanning == false)
    }

    @Test func discoverServicesWithNilDeviceDoesNothing() async {
        let viewModel = makeViewModel()
        // device is nil

        await viewModel.discoverServices()

        #expect(viewModel.isDiscovering == false)
    }

}

// MARK: - Row matching, label capture and suggestions

extension DeviceDetailViewModelTests {
    // MARK: - #463: the row is found by device match within its network

    func scanned(_ ip: String, mac: String?, network: UUID, hostname: String? = nil) -> DiscoveredDevice {
        DiscoveredDevice(
            ipAddress: ip, hostname: hostname, vendor: nil, macAddress: mac,
            latency: nil, discoveredAt: Date(), source: .local, networkProfileID: network
        )
    }

    @Test func twoNetworksSharingAnIPKeepSeparateRows() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let home = UUID(), office = UUID()
        let discovery = MockDeviceDiscoveryService()
        let viewModel = makeViewModel(deviceDiscoveryService: discovery)

        discovery.discoveredDevices = [scanned("192.168.1.10", mac: nil, network: home)]
        viewModel.loadDevice(ipAddress: "192.168.1.10", context: context)
        viewModel.device?.notes = "home printer"

        discovery.discoveredDevices = [scanned("192.168.1.10", mac: nil, network: office)]
        viewModel.loadDevice(ipAddress: "192.168.1.10", context: context)
        #expect(viewModel.device?.notes == nil)
        #expect(viewModel.device?.networkProfileID == office)

        discovery.discoveredDevices = [scanned("192.168.1.10", mac: nil, network: home)]
        viewModel.loadDevice(ipAddress: "192.168.1.10", context: context)
        #expect(viewModel.device?.notes == "home printer")
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).count == 2)
    }

    /// #456: the label's MAC belongs to a device the scan sees but that has no saved row yet.
    /// Writing it to the open device's row would hand that row, notes and all, to the other
    /// device at the next load, since the match goes by MAC before IP. (Test shape from the PR
    /// agent's fix on #560.)
    @Test func labelMACOfAnUnsavedScannedDeviceDoesNotMoveTheRow() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let home = UUID()
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [
            scanned("192.168.1.10", mac: nil, network: home),
            scanned("192.168.1.11", mac: "3C:22:FB:0A:1B:2C", network: home)
        ]
        let viewModel = makeViewModel(deviceDiscoveryService: discovery)
        viewModel.loadDevice(ipAddress: "192.168.1.10", context: context)
        let row = try #require(viewModel.device)
        row.notes = "hall closet"

        let rows = try context.fetch(FetchDescriptor<LocalDevice>())
        let scan = DeviceDetailViewModel.liveScan(discovery).filter { $0.networkProfileID == row.networkProfileID }
        let values = LabelValues(model: "NW-AC1200", mac: "3C:22:FB:0A:1B:2C")
        let outcome = LabelCapture.save(values, to: row, among: rows, scanned: scan)
        #expect(outcome == .belongsTo(.scanned(ipAddress: "192.168.1.11")))
        #expect(row.macAddress.isEmpty)

        viewModel.loadDevice(ipAddress: "192.168.1.10", context: context)
        #expect(viewModel.device === row, "The device keeps its own row")
        #expect(viewModel.device?.modelName == "NW-AC1200")
        viewModel.loadDevice(ipAddress: "192.168.1.11", context: context)
        #expect(viewModel.device !== row)
        #expect(viewModel.device?.notes == nil, "The other device doesn't get this device's notes")
        #expect(viewModel.device?.modelName == nil)
    }

    @Test func aRowSavedWithoutANetworkIsAdoptedByTheFirstNetworkThatOpensIt() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let legacy = LocalDevice(ipAddress: "192.168.1.20", macAddress: "")
        legacy.customName = "NAS"
        context.insert(legacy)
        let home = UUID()
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [scanned("192.168.1.20", mac: nil, network: home)]
        let viewModel = makeViewModel(deviceDiscoveryService: discovery)

        viewModel.loadDevice(ipAddress: "192.168.1.20", context: context)

        #expect(viewModel.device?.customName == "NAS")
        #expect(viewModel.device?.networkProfileID == home)
    }

    @Test func aDeviceThatMovedToAnotherIPKeepsItsRow() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let home = UUID()
        let saved = LocalDevice(ipAddress: "192.168.1.30", macAddress: "3C:22:FB:00:00:30", networkProfileID: home)
        saved.customName = "Studio"
        context.insert(saved)
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [scanned("192.168.1.31", mac: "3C:22:FB:00:00:30", network: home)]
        let viewModel = makeViewModel(deviceDiscoveryService: discovery)

        viewModel.loadDevice(ipAddress: "192.168.1.31", context: context)

        #expect(viewModel.device?.customName == "Studio")
        #expect(viewModel.device?.ipAddress == "192.168.1.31")
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).count == 1)
    }

    @Test func aCachedDeviceOpensItsNetworksRow() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let home = UUID()
        let saved = LocalDevice(ipAddress: "192.168.1.40", macAddress: "", networkProfileID: home)
        saved.notes = "garage"
        context.insert(saved)
        // The list showed a cached result: the live scan array is empty.
        let viewModel = makeViewModel(deviceDiscoveryService: MockDeviceDiscoveryService())

        viewModel.loadDevice(ipAddress: "192.168.1.40", networkID: home, context: context)

        #expect(viewModel.device?.notes == "garage")
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).count == 1)
    }

    @Test func aNewcomerAtAMovedDevicesOldAddressGetsItsOwnRow() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let home = UUID()
        let laptop = LocalDevice(ipAddress: "192.168.1.50", macAddress: "3C:22:FB:00:00:50", networkProfileID: home)
        laptop.notes = "Blake's laptop"
        context.insert(laptop)
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [
            scanned("192.168.1.51", mac: "3C:22:FB:00:00:50", network: home), // the laptop moved
            scanned("192.168.1.50", mac: nil, network: home)                  // something new took .50
        ]
        let viewModel = makeViewModel(deviceDiscoveryService: discovery)

        viewModel.loadDevice(ipAddress: "192.168.1.50", networkID: home, context: context)

        #expect(viewModel.device?.notes == nil)
        #expect(laptop.ipAddress == "192.168.1.50")
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).count == 2)
    }

    @Test func aCachedDeviceWhoseIPChangedOpensItsRowByMAC() throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let home = UUID()
        let saved = LocalDevice(ipAddress: "192.168.1.60", macAddress: "3C:22:FB:00:00:60", networkProfileID: home)
        saved.notes = "studio"
        context.insert(saved)
        let viewModel = makeViewModel(deviceDiscoveryService: MockDeviceDiscoveryService())

        viewModel.loadDevice(ipAddress: "192.168.1.61", networkID: home, macAddress: "3C:22:FB:00:00:60", context: context)

        #expect(viewModel.device?.notes == "studio")
        #expect(try context.fetch(FetchDescriptor<LocalDevice>()).count == 1)
    }

    func makeViewModel(
        macLookupService: any MACVendorLookupServiceProtocol = MockMACVendorLookupService(vendor: nil),
        nameResolver: any DeviceNameResolverProtocol = MockDeviceNameResolver(hostname: nil),
        portScanner: any PortScannerServiceProtocol = MockPortScannerService(),
        bonjourService: any BonjourDiscoveryServiceProtocol = MockBonjourDiscoveryService(),
        deviceDiscoveryService: any DeviceDiscoveryServiceProtocol = MockDeviceDiscoveryService(),
        insight: MockInsightService = MockInsightService(isAvailable: false),
        suggestionDefaults: UserDefaults = UserDefaults(suiteName: "DeviceDetailViewModelTests.\(UUID().uuidString)") ?? UserDefaults(),
        joinClock: NetworkJoinClock = .forTests
    ) -> DeviceDetailViewModel {
        DeviceDetailViewModel(
            macLookupService: macLookupService,
            nameResolver: nameResolver,
            portScanner: portScanner,
            bonjourService: bonjourService,
            deviceDiscoveryService: deviceDiscoveryService,
            suggester: DeviceSuggester(service: insight, store: DeviceSuggestionStore(defaults: suggestionDefaults)),
            joinClock: joinClock
        )
    }

    // MARK: - Identity suggestion (#449)

    func suggestingViewModel(
        _ insight: MockInsightService,
        discovery: MockDeviceDiscoveryService = MockDeviceDiscoveryService()
    ) -> DeviceDetailViewModel {
        makeViewModel(deviceDiscoveryService: discovery, insight: insight)
    }

    @Test func suggestionIsAppliedAfterLoad() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let insight = MockInsightService(suggestion: DeviceSuggestion(deviceType: .tv, maker: "Samsung", model: "Q80", confidence: .high))
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [scannedNamed("192.168.1.90")]
        let viewModel = suggestingViewModel(insight, discovery: discovery)

        viewModel.loadDevice(ipAddress: "192.168.1.90", context: context)
        await viewModel.suggestionTask?.value

        #expect(insight.suggestionRequests.count == 1)
        #expect(viewModel.isShowingSuggestion)
        #expect(viewModel.suggestedType == .tv)
        #expect(viewModel.device?.maker == "Samsung")
        #expect(viewModel.device?.identity.maker?.source == .modelSuggestion)
        // The type is held aside until the user accepts it.
        #expect(viewModel.device?.deviceType == .unknown)
    }

    @Test func unavailableModelMakesNoCallAndShowsNothing() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let insight = MockInsightService(isAvailable: false, suggestion: DeviceSuggestion(maker: "Samsung", confidence: .high))
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [scannedNamed("192.168.1.90")]
        let viewModel = suggestingViewModel(insight, discovery: discovery)

        viewModel.loadDevice(ipAddress: "192.168.1.90", context: context)
        await viewModel.suggestionTask?.value

        #expect(insight.suggestionRequests.isEmpty)
        #expect(!viewModel.isShowingSuggestion)
        #expect(viewModel.suggestedType == nil)
    }

    @Test func acceptStampsValuesAsUserConfirmedAndSetsType() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let insight = MockInsightService(suggestion: DeviceSuggestion(deviceType: .tv, maker: "Samsung", model: "Q80", confidence: .high))
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [scannedNamed("192.168.1.90")]
        let viewModel = suggestingViewModel(insight, discovery: discovery)
        viewModel.loadDevice(ipAddress: "192.168.1.90", context: context)
        await viewModel.suggestionTask?.value

        viewModel.acceptSuggestion()

        #expect(viewModel.device?.identity.maker == IdentityValue("Samsung", source: .userConfirmed))
        #expect(viewModel.device?.identity.model == IdentityValue("Q80", source: .userConfirmed))
        #expect(viewModel.device?.deviceType == .tv)
        #expect(!viewModel.isShowingSuggestion)
        #expect(viewModel.suggestedType == nil)
    }

    @Test func enrichmentThatFindsAHostnameAsksForASuggestion() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let insight = MockInsightService(suggestion: DeviceSuggestion(deviceType: .tv, maker: "Samsung", confidence: .high))
        let discovery = MockDeviceDiscoveryService()
        let viewModel = makeViewModel(
            nameResolver: MockDeviceNameResolver(hostname: "samsung-tv.lan"), deviceDiscoveryService: discovery, insight: insight
        )

        // A row with no name or service: nothing to ask about yet.
        openListed(viewModel, in: discovery, ip: "192.168.1.91", mac: "", context: context)
        await viewModel.suggestionTask?.value
        #expect(insight.suggestionRequests.isEmpty)

        await viewModel.enrichDevice(bonjourServices: [])
        await viewModel.suggestionTask?.value

        #expect(insight.suggestionRequests.count == 1)
        #expect(insight.suggestionRequests.first?.resolvedHostname == "samsung-tv.lan")
        #expect(viewModel.suggestedType == .tv)
        #expect(viewModel.isShowingSuggestion)
    }

    @Test func portScanThatChangesTheEvidenceAsksAgain() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let insight = MockInsightService(suggestion: DeviceSuggestion(deviceType: .tv, maker: "Samsung", confidence: .high))
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [scannedNamed("192.168.1.90")]
        let scanner = MockPortScannerService()
        scanner.mockResults = [PortScanResult(port: 8080, state: .open)]
        let viewModel = makeViewModel(portScanner: scanner, deviceDiscoveryService: discovery, insight: insight)
        viewModel.loadDevice(ipAddress: "192.168.1.90", context: context)
        await viewModel.suggestionTask?.value
        #expect(insight.suggestionRequests.count == 1)

        await viewModel.scanPorts()
        await viewModel.suggestionTask?.value

        #expect(insight.suggestionRequests.count == 2)
        #expect(insight.suggestionRequests.last?.openPorts == [8080])
    }

    @Test func dismissRemovesSuggestionAndItStaysGoneOnNextLoad() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let insight = MockInsightService(suggestion: DeviceSuggestion(deviceType: .tv, maker: "Samsung", model: "Q80", confidence: .high))
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [scannedNamed("192.168.1.90")]
        let viewModel = suggestingViewModel(insight, discovery: discovery)
        viewModel.loadDevice(ipAddress: "192.168.1.90", context: context)
        await viewModel.suggestionTask?.value

        viewModel.dismissSuggestion()
        #expect(!viewModel.isShowingSuggestion)
        #expect(viewModel.device?.maker == nil)
        #expect(viewModel.device?.modelName == nil)

        viewModel.loadDevice(ipAddress: "192.168.1.90", context: context)
        await viewModel.suggestionTask?.value

        #expect(insight.suggestionRequests.count == 1)
        #expect(!viewModel.isShowingSuggestion)
        #expect(viewModel.device?.maker == nil)
        #expect(viewModel.suggestedType == nil)
    }

    @Test func scanValueFromHigherSourceReplacesSuggestion() async throws {
        let (container, context) = try makeInMemoryStore()
        defer { withExtendedLifetime(container) {} }
        let insight = MockInsightService(suggestion: DeviceSuggestion(maker: "Samsung", model: "Q80", confidence: .high))
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [scannedNamed("192.168.1.90")]
        let viewModel = suggestingViewModel(insight, discovery: discovery)
        viewModel.loadDevice(ipAddress: "192.168.1.90", context: context)
        await viewModel.suggestionTask?.value
        #expect(viewModel.device?.maker == "Samsung")

        discovery.discoveredDevices = [
            DiscoveredDevice(
                ipAddress: "192.168.1.90", hostname: "livingroom-tv", vendor: nil, macAddress: nil,
                latency: nil, discoveredAt: Date(), source: .local,
                identity: DeviceIdentity(maker: IdentityValue("LG", source: .upnp), model: IdentityValue("OLED55", source: .upnp))
            )
        ]
        viewModel.loadDevice(ipAddress: "192.168.1.90", context: context)
        await viewModel.suggestionTask?.value

        #expect(viewModel.device?.identity.maker == IdentityValue("LG", source: .upnp))
        #expect(viewModel.device?.identity.model == IdentityValue("OLED55", source: .upnp))
        #expect(!viewModel.isShowingSuggestion)
    }

    func scannedNamed(_ ip: String) -> DiscoveredDevice {
        DiscoveredDevice(ipAddress: ip, hostname: "livingroom-tv", vendor: nil, macAddress: nil, latency: nil, discoveredAt: Date(), source: .local)
    }

    func makeInMemoryStore() throws -> (ModelContainer, ModelContext) {
        let schema = Schema([
            LocalDevice.self,
            MonitoringTarget.self,
            ToolResult.self,
            SpeedTestResult.self,
            PairedMac.self
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        HostedPageStores.keep(container)
        return (container, container.mainContext)
    }
}
