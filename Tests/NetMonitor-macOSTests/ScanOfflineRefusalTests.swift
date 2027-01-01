import AppKit
import CoreWLAN
import Foundation
@testable import NetMonitorCore
import NetworkScanKit
import SwiftData
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// What an offline scan would still hear: one stray device, so a scan that runs counts the rest as missed.
private struct StrayAnswerPhase: ScanPhase, Sendable {
    let id: ScanPhaseID = "offlineStray"
    let displayName = "Stray"
    let weight: Double = 1.0
    func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
        await accumulator.upsert(DiscoveredDevice(
            ipAddress: "10.20.0.99", hostname: "stray", vendor: nil, macAddress: "AC:DE:48:00:00:99",
            latency: 1, discoveredAt: Date(), source: .local
        ))
    }
}

/// The interfaces a test turns off and on.
@MainActor
private final class Interfaces {
    var up: [NetworkUtilities.InterfaceIPv4] = []
    var isDetected = true
    var type = ConnectionType.ethernet
    /// How often the coordinator has read them.
    var reads = 0
    /// Keeps the test's store alive: the coordinator holds only its context.
    var store: ModelContainer?
}

/// #926: with no local network, a network that was detected automatically isn't scanned.
@Suite("Offline scan refusal (#926)", .serialized)
@MainActor
struct ScanOfflineRefusalTests {
    private let interfaces = Interfaces()
    private let clock = TestClock(Date(timeIntervalSince1970: 1_790_000_000))

    private func make(on interface: String = "en1") throws -> (DeviceDiscoveryCoordinator, NetworkProfileManager, NetworkProfile) {
        let network = NetworkUtilities.IPv4Network(
            networkAddress: 0x0A14_0000, broadcastAddress: 0x0A14_00FF, interfaceAddress: 0x0A14_0005, netmask: 0xFFFF_FF00
        )
        let home = NetworkProfile(interfaceName: interface, ipAddress: "10.20.0.5", network: network, connectionType: interfaces.type)
        let manager = NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [interfaces] in
            MainActor.assumeIsolated { interfaces.isDetected ? [home] : [] }
        })
        let schema = Schema([LocalDevice.self, NetworkTarget.self, TargetMeasurement.self, SessionRecord.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        interfaces.store = container
        let coordinator = DeviceDiscoveryCoordinator(
            modelContext: container.mainContext,
            bonjourScanner: BonjourDiscoveryService(makeBrowser: { _, _ in NoOpScanBrowser() }),
            networkProfileManager: manager,
            localInterfaces: { [interfaces] in
                MainActor.assumeIsolated {
                    interfaces.reads += 1
                    return interfaces.up
                }
            },
            pipelineFactory: { _ in ScanPipeline(steps: [ScanPipeline.Step(phases: [StrayAnswerPhase()], concurrent: false)]) },
            portChecker: { _, _, _ in false },
            scanHistory: .forTesting(),
            clock: { [clock] in clock.now },
            dispatcher: DeviceEventDispatcher(),
            joinClock: .forTests
        )
        let saved = manager.profiles.first { $0.discoveryMethod == .auto } ?? home
        return (coordinator, manager, saved)
    }

    @Test func aUsersScanOfADetectedNetworkIsRefusedAndSaid() throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }

        #expect(!coordinator.rescan(.user(home)))
        #expect(!coordinator.isScanning)
        #expect(coordinator.scanLackedNetwork)
    }

    @Test func automaticScansAreRefusedWithoutAWord() throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }

        for reason in [ScanReason.launch, .periodic, .menuBar, .companion, .identified, .networkChanged, .replacement(manual: nil)] {
            #expect(!coordinator.rescan(reason), "\(reason.logLabel)")
        }
        #expect(!coordinator.startScan())
        coordinator.scanNetwork(home)
        #expect(!coordinator.isScanning)
        #expect(!coordinator.scanLackedNetwork)
    }

    @Test func threeOfflineScansOverFifteenMinutesLeaveDevicesAsTheyWere() async throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }
        coordinator.reconcileScan(
            [DeviceDiscoveryCoordinatorReconcileTests.device("10.20.0.2", "nas", mac: "AC:DE:48:00:00:02", latency: 4)],
            profileID: home.id
        )
        let seen = clock.now

        for _ in 0..<3 {
            clock.advance(minutes: 8)
            coordinator.rescan(.periodic)
            coordinator.rescan(.user(home))
            try await HostedWindow.waitUntil("the scan ends") { !coordinator.isScanning }
        }

        let row = try #require(coordinator.discoveredDevices.first { $0.ipAddress == "10.20.0.2" })
        #expect(coordinator.discoveredDevices.count == 1)
        #expect(row.status == .online)
        #expect(row.lastSeen == seen)
        #expect(coordinator.lastScanTime(for: home.id) == seen)
    }

    /// A LAN, and a Mac with only a VPN (#915): each clears the notice when its interface is back.
    @Test(arguments: [("en1", []), ("utun4", []), ("en1", ["bridge100"])])
    func scanOnDevicesShowsTheNoticeUntilTheNetworkIsBack(interface: String, bridges: [String]) async throws {
        let (coordinator, _, _) = try make(on: interface)
        defer { coordinator.stopScan() }
        interfaces.up = bridges.map { ($0, "192.168.64.1") } // A virtual machine's, up without a network (#1228).
        let store = try #require(interfaces.store)
        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let hosted = HostedWindow()
        defer { hosted.close() }
        hosted.show(NavigationStack { DevicesView() }.environment(coordinator).modelContainer(store))
        let identifier = "devices_label_noLocalNetwork"

        try await HostedWindow.waitUntil("Scan is on screen") { hosted.shows("devices_button_scan") }
        #expect(!hosted.shows(identifier))
        hosted.press("devices_button_scan")
        try await HostedWindow.waitUntil("the notice is on screen") { hosted.shows(identifier) }
        hosted.savePicture("926-devices-offline-\(([interface] + bridges).joined(separator: "-"))")
        interfaces.up = [(interface, "10.20.0.5")]

        try await HostedWindow.waitUntil("the notice goes without a scan") { !hosted.shows(identifier) }
        #expect(!coordinator.isScanning)
    }

    @Test func theRecheckStopsWithTheNoticeAndNeverScans() async throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }
        let store = try #require(interfaces.store)
        let identifier = "devices_label_noLocalNetwork"
        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let hosted = HostedWindow()
        defer { hosted.close() }
        coordinator.rescan(.user(home))
        hosted.show(NavigationStack { DevicesView() }.environment(coordinator).modelContainer(store))
        try await HostedWindow.waitUntil("the notice is on screen") { hosted.shows(identifier) }
        let shown = interfaces.reads
        try await HostedWindow.waitUntil("it rechecks while shown") { interfaces.reads > shown }

        interfaces.up = [("en1", "10.20.0.5")]
        try await HostedWindow.waitUntil("the notice goes") { !hosted.shows(identifier) }
        var reads = interfaces.reads
        // Two rechecks' time: nothing is left to read them.
        try await Task.sleep(for: .seconds(5))
        #expect(interfaces.reads == reads)
        #expect(!coordinator.isScanning)

        interfaces.up = []
        coordinator.rescan(.user(home))
        try await HostedWindow.waitUntil("the notice is back") { hosted.shows(identifier) }
        hosted.close()
        reads = interfaces.reads
        try await Task.sleep(for: .seconds(5))
        #expect(interfaces.reads == reads)
        #expect(coordinator.scanLackedNetwork)
        #expect(!coordinator.isScanning)
    }

    @Test func aRefusedScanLeavesAWaitingReplacementAlone() async throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }
        var replaced = false
        coordinator.replacementScans.scanDropped {
            replaced = true
            return true
        }

        #expect(!coordinator.rescan(.user(home)))

        try await HostedWindow.waitUntil("the replacement still runs") { replaced }
    }

    /// The recheck is for the network that was refused, not the one scanned last.
    @Test func theNoticeStaysAfterAnEarlierScanOfANetworkAddedByHand() throws {
        let (coordinator, manager, home) = try make()
        defer { coordinator.stopScan() }
        let office = try #require(manager.addProfile(gateway: "10.30.0.1", subnet: "10.30.0.0/24", name: "Office"))
        #expect(coordinator.rescan(.user(office)))
        coordinator.stopScan()
        #expect(!coordinator.rescan(.user(home)))

        coordinator.recheckLackedNetwork()

        #expect(coordinator.scanLackedNetwork)
    }

    @Test func anAcceptedScanForgetsTheRefusedNetwork() throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }
        coordinator.rescan(.user(home))
        #expect(coordinator.refusedTarget?.id == home.id)

        interfaces.up = [("en1", "10.20.0.5")]
        coordinator.rescan(.user(home))

        #expect(coordinator.refusedTarget == nil)
    }

    @Test func aNetworkAddedByHandStillScans() throws {
        let (coordinator, manager, _) = try make()
        defer { coordinator.stopScan() }
        let office = try #require(manager.addProfile(gateway: "10.30.0.1", subnet: "10.30.0.0/24", name: "Office"))

        #expect(coordinator.rescan(.user(office)))
        #expect(coordinator.isScanning)
        #expect(!coordinator.scanLackedNetwork)
    }

    @Test func aCompanionNetworkStillScans() throws {
        let (coordinator, manager, _) = try make()
        defer { coordinator.stopScan() }
        let paired = try #require(manager.upsertCompanionProfile(gateway: "10.40.0.1", subnet: "10.40.0.0/24", name: "Paired"))
        #expect(paired.discoveryMethod == .companion)

        #expect(coordinator.rescan(.user(paired)))
        #expect(coordinator.isScanning)
        #expect(!coordinator.scanLackedNetwork)
    }

    /// #915: a Mac with only a VPN up does what it did before.
    @Test func aVPNOnlyMacScansItsNetwork() throws {
        let (coordinator, _, tunnel) = try make(on: "utun4")
        defer { coordinator.stopScan() }
        interfaces.up = [("utun4", "10.20.0.5")]

        #expect(coordinator.rescan(.user(tunnel)))
        #expect(coordinator.isScanning)
        #expect(!coordinator.scanLackedNetwork)
    }

    @Test func aNetworkChangeWithNoNetworkLeavesTheRunningScanAlone() throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }
        interfaces.up = [("en1", "10.20.0.5")]
        #expect(coordinator.rescan(.user(home)))
        interfaces.up = []

        #expect(!coordinator.rescan(.networkChanged))
        #expect(coordinator.isScanning)
    }

    @Test func backOnlineScanWorks() throws {
        let (coordinator, _, home) = try make()
        defer { coordinator.stopScan() }
        coordinator.rescan(.user(home))

        interfaces.up = [("en1", "10.20.0.5")]

        #expect(coordinator.rescan(.user(home)))
        #expect(coordinator.isScanning)
        #expect(!coordinator.scanLackedNetwork)
    }

    // MARK: - The menu bar (#1225)

    private let lan = (name: "en1", address: "10.20.0.5"), vpn = (name: "utun4", address: "192.0.2.77")

    @Test(arguments: [
        ("en1", ["en1", "utun4"], true), ("en1", ["en5"], true), ("utun4", ["utun4"], true), ("en1", ["utun4"], false), ("en1", [], false),
        ("en1", ["bridge100"], false), ("bridge100", ["bridge100"], false), ("bridge0", ["bridge0", "bridge100"], true)
    ])
    func theMacIsOnItsNetworkWhenAScanCouldRun(network: String, up: [String], isConnected: Bool) throws {
        let (coordinator, _, home) = try make(on: network)
        interfaces.up = up.map { ($0, "10.20.0.5") }
        #expect(coordinator.connectedNetwork?.id == (isConnected ? home.id : nil))
        interfaces.isDetected = false // The address can still be there when the link isn't running.
        #expect(coordinator.connectedNetwork == nil)
    }

    /// A Mac that never had a network isn't on the one added by hand, also while that one is shown.
    @Test func aNetworkAddedByHandIsNotTheMacsOwn() throws {
        interfaces.isDetected = false
        let (coordinator, manager, _) = try make()
        defer { coordinator.stopScan() }
        let office = try #require(manager.addProfile(gateway: "10.30.0.1", subnet: "10.30.0.0/24", name: "Office"))
        #expect(coordinator.rescan(.user(office)))
        #expect(coordinator.networkProfile?.id == office.id)
        #expect(coordinator.connectedNetwork == nil)
    }

    private func makeSession() throws -> MonitoringSession {
        try MonitoringSession(modelContext: #require(interfaces.store).mainContext, defaults: InMemoryDefaults())
    }

    private func withPopover(_ body: @MainActor (HostedWindow) async throws -> Void) async throws {
        let (coordinator, _, _) = try make()
        interfaces.up = [lan, vpn]
        let hosted = HostedWindow()
        hosted.window.setContentSize(NSSize(width: 360, height: 540))
        HostedWindow.readTextAsAccessibility(true)
        defer {
            hosted.close()
            HostedWindow.readTextAsAccessibility(false)
        }
        try hosted.show(MenuBarPopoverView(session: makeSession(), deviceDiscovery: coordinator, findRouter: { "10.20.0.1" }, onClose: {}))
        try await HostedWindow.waitUntil("the popover says Online") { hosted.texts.contains("Online") }
        #expect(hosted.texts.contains("Gateway: 10.20.0.1"))
        try await body(hosted)
    }

    @Test func anOpenPopoverSaysOfflineWhenTheNetworkGoes() async throws {
        try await withPopover { hosted in
            hosted.savePicture("1225-popover-online")
            interfaces.up = [vpn]
            try await HostedWindow.waitUntil("it says Offline") { hosted.texts.contains("Offline") }
            #expect(hosted.texts.contains("No Connection"))
            #expect(!hosted.texts.contains { $0 == "Online" || $0.hasPrefix("Gateway: ") })
            hosted.savePicture("1225-popover-offline")
            interfaces.up = [("en5", "10.20.0.6")]
            try await HostedWindow.waitUntil("it says Online again, on another interface") { hosted.texts.contains("Online") }
            #expect(hosted.texts.contains("Gateway: 10.20.0.1"))
            hosted.savePicture("1225-popover-back")
            interfaces.up = [("bridge100", "192.168.64.1")] // Only a virtual machine's bridge is left (#1228).
            try await HostedWindow.waitUntil("it says Offline with only the bridge") { hosted.texts.contains("Offline") }
            hosted.savePicture("1228-popover-bridge-only")
        }
    }

    @Test func aPopoverClosedMeanwhileSaysOfflineWhenItOpens() async throws {
        try await withPopover { hosted in
            hosted.window.orderOut(nil)
            interfaces.up = [vpn]
            hosted.window.orderBack(nil) // The same window: a new popover would say nothing about reopening.
            try await HostedWindow.waitUntil("it says Offline") { hosted.texts.contains("Offline") }
        }
    }

    @Test func theIconTurnsRedWhileTheNetworkIsGone() async throws {
        let (coordinator, _, _) = try make()
        interfaces.up = [lan]
        let controller = try MenuBarController(monitoringSession: makeSession(), deviceDiscovery: coordinator)
        controller.setup()
        defer { controller.teardown() }
        let item = Mirror(reflecting: controller).children.first { $0.label == "_statusItem" }?.value as? NSStatusItem
        let button = try #require(item?.button)
        func shows(_ symbol: String, _ tint: NSColor) -> Bool {
            let picture = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.tiffRepresentation
            return button.contentTintColor == tint && picture != nil && button.image?.tiffRepresentation == picture
        }
        try await HostedWindow.waitUntil("the icon is green") { shows(ConnectionType.ethernet.iconName, .systemGreen) }
        interfaces.up = [vpn]
        try await HostedWindow.waitUntil("the icon is red and crossed out") { shows("wifi.slash", .systemRed) }
        interfaces.up = [lan]
        try await HostedWindow.waitUntil("the icon is green again") { shows(ConnectionType.ethernet.iconName, .systemGreen) }
    }

    /// The type this Mac detects for its own `en0`: a Mac mini's is its cable, a MacBook's is its Wi-Fi (#1229).
    nonisolated private static func detectedEn0() -> ConnectionType? {
        NetworkProfileManager.detectActiveProfiles().first { $0.interfaceName == "en0" }?.connectionType
    }

    @Test(.enabled("en0 isn't live on this Mac") { detectedEn0() != nil })
    func theMenuBarSaysWhatThisMacIsConnectedWith() async throws {
        interfaces.type = try #require(Self.detectedEn0())
        let (coordinator, _, _) = try make(on: "en0")
        interfaces.up = [("en0", "10.20.0.5")]
        let session = try makeSession(), hosted = HostedWindow()
        let controller = MenuBarController(monitoringSession: session, deviceDiscovery: coordinator)
        controller.setup()
        hosted.window.setContentSize(NSSize(width: 360, height: 540))
        HostedWindow.readTextAsAccessibility(true)
        defer {
            controller.teardown()
            hosted.close()
            HostedWindow.readTextAsAccessibility(false)
        }
        hosted.show(MenuBarPopoverView(session: session, deviceDiscovery: coordinator, findRouter: { "10.20.0.1" }, onClose: {}))
        try await HostedWindow.waitUntil("the popover says Online") { hosted.texts.contains("Online") }
        hosted.savePicture("1229-popover")

        let actual: ConnectionType = CWWiFiClient.shared().interface()?.interfaceName == "en0" ? .wifi : .ethernet
        #expect(hosted.texts.contains(actual.displayName), "the popover names the connection")
        let item = Mirror(reflecting: controller).children.first { $0.label == "_statusItem" }?.value as? NSStatusItem
        let symbol = try #require(NSImage(systemSymbolName: actual.iconName, accessibilityDescription: nil)?.tiffRepresentation)
        try await HostedWindow.waitUntil("the menu bar icon is its symbol") { item?.button?.image?.tiffRepresentation == symbol }
    }
}

extension HostedWindow {
    /// Whether anything in the window, toolbar included, has this accessibility identifier.
    fileprivate func shows(_ identifier: String) -> Bool {
        element(identifier) != nil
    }

    /// Presses the control with this accessibility identifier, as an assistive client would.
    fileprivate func press(_ identifier: String) {
        _ = element(identifier)?.perform(NSSelectorFromString("accessibilityPerformPress"))
    }

    /// This window alone, title bar and toolbar included, as a PNG in the test's temporary directory.
    func savePicture(_ name: String) {
        guard let frame = window.contentView?.superview, let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
        else { return }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        let url = FileManager.default.temporaryDirectory.appending(path: "\(name).png")
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
        print("PICTURE \(url.path)")
    }
}
