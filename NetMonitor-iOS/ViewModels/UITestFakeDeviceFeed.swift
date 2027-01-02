import Foundation
import NetMonitorCore
import NetworkScanKit
import UIKit

/// Deterministic device fixture for UI tests (see #318).
///
/// When enabled via `UITEST_FAKE_DEVICES=1`, `devices` returns a small fixed
/// device set, and `startIfNeeded()` keeps bumping an internal tick every
/// ~750ms so `devices`' latency values change over time. Because this type
/// is itself `@Observable`, a `DashboardViewModel` that reads `devices` from
/// its own tracked `discoveredDevices` computed property re-publishes on
/// the same timer -- reproducing the "view model keeps publishing during a
/// scan" condition that caused #318, without depending on real ARP/Bonjour
/// discovery (not reliably available on automation hardware).
///
/// Inert (`isEnabled == false`) in production. UI tests get it by default (#1056).
@MainActor
@Observable
final class UITestFakeDeviceFeed {
    static let isEnabled: Bool =
        UITestBootstrap.isUITesting && ProcessInfo.processInfo.environment["UITEST_FAKE_DEVICES"] == "1"

    /// With `UITEST_FAKE_SUGGESTION=1` too, the devices have no MAC-prefix maker and device
    /// detail asks a fixed-suggestion service, so the suggested maker shows (#449).
    static let suggestsIdentity: Bool =
        isEnabled && ProcessInfo.processInfo.environment["UITEST_FAKE_SUGGESTION"] == "1"

    /// With the fake Mac answering `identity.v1` too (`UITEST_FAKE_MAC_MODEL=1`, #586), the devices
    /// have no MAC-prefix maker and device detail asks the Mac: the phone's own model is off.
    static let asksMacForIdentity: Bool = isEnabled && UITestFakeMacModel.isActive

    /// Whether the devices are the identity fixture: no MAC-prefix maker, and listed in detail's scan.
    static let isIdentityFixture: Bool = suggestsIdentity || asksMacForIdentity

    private(set) var tick: Int = 0
    private var task: Task<Void, Never>?

    private static let deviceIDs: [UUID] = (0..<5).map { _ in UUID() }

    var devices: [DiscoveredDevice] {
        (0..<5).map { index in
            DiscoveredDevice(
                id: Self.deviceIDs[index],
                ipAddress: "192.168.1.\(10 + index)",
                hostname: "uitest-device-\(index)",
                vendor: Self.isIdentityFixture ? nil : "UITest Vendor",
                macAddress: "AA:BB:CC:DD:EE:0\(index)",
                latency: Double(10 + ((tick + index) % 5) * 3),
                discoveredAt: Date(),
                source: .local,
                // The UI-test network, as the fake scan stamps it: detail opened from the list then
                // finds the rows scans saved there (#582).
                networkProfileID: UITestBootstrap.networkProfileID
            )
        } + UITestBootstrap.cachedScanDevices + Self.cachedDetailDevice
    }

    #if DEBUG
    private static let cachedDetailID = UUID()
    #endif

    private static var cachedDetailDevice: [DiscoveredDevice] {
        #if DEBUG
        guard isEnabled, ProcessInfo.processInfo.arguments.contains("--uitesting"),
              ProcessInfo.processInfo.environment["UITEST_SCAN_CACHED_DEVICE"] == "detail" else { return [] }
        return [DiscoveredDevice(
            id: cachedDetailID, ipAddress: "192.0.2.99", hostname: "uitest-cached", vendor: "Example Maker",
            macAddress: "02:00:00:07:20:99", latency: 7, discoveredAt: Date(), source: .local,
            networkProfileID: UITestBootstrap.networkProfileID, isCached: true
        )]
        #else
        return []
        #endif
    }

    func startIfNeeded() {
        guard Self.isEnabled, task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled, let self else { return }
                self.tick += 1
            }
        }
    }
}

// MARK: - UI-test discovery

/// The discovery service UI tests get with `UITEST_FAKE_DEVICES=1` (#491 D9). A scan sets
/// `isScanning`, holds it for `hold` so observers see both states, then publishes the fixture
/// devices stamped with `UITestBootstrap.networkProfileID` and clears `isScanning`.
@MainActor
@Observable
final class UITestFakeDiscoveryService: DeviceDiscoveryServiceProtocol {
    private(set) var discoveredDevices: [DiscoveredDevice] = []
    private(set) var isScanning = false
    private(set) var scanProgress: Double = 0
    private(set) var scanPhase: ScanDisplayPhase = .idle
    private(set) var lastScanDate: Date?
    /// The fixture's list always describes the fixture's fixed network, so it is always current: the
    /// host's real path updates (the simulator shares its network) say nothing about it (#628). The
    /// completed scan's token is stamped as the real discovery's, so the path-change seam still drops
    /// a scan before it is saved.
    var discoveredDevicesToken: JoinToken? {
        joinClock.token(for: nil)
    }

    private(set) var completedScanToken: JoinToken?
    private(set) var droppedScanCount = 0
    private(set) var lastScanLackedNetwork = false
    var lastScanIsCurrent: Bool { !lastScanLackedNetwork }
    private let devices: @MainActor () -> [DiscoveredDevice]
    private let hold: Duration
    private var scans = 0

    private let joinClock: NetworkJoinClock

    init(
        devices: @escaping @MainActor () -> [DiscoveredDevice] = UITestFakeDiscoveryService.fixtureDevices, hold: Duration = .milliseconds(300),
        joinClock: NetworkJoinClock = .shared
    ) {
        self.devices = devices
        self.hold = hold
        self.joinClock = joinClock
    }

    /// The UI-test feed's devices on the UI-test network.
    static func fixtureDevices() -> [DiscoveredDevice] {
        UITestFakeDeviceFeed().devices.map { device in
            DiscoveredDevice(
                id: device.id,
                ipAddress: device.ipAddress,
                hostname: device.hostname,
                vendor: device.vendor,
                macAddress: device.macAddress,
                latency: device.latency,
                discoveredAt: device.discoveredAt,
                source: device.source,
                networkProfileID: UITestBootstrap.networkProfileID,
                isCached: device.isCached
            )
        } + UITestBootstrap.ruleScanDevices + UITestBootstrap.bonjourGroupScanDevices()
    }

    /// The one fake discovery the app uses under `UITEST_FAKE_DEVICES`: the dashboard and device
    /// detail see the same list and token (#628).
    static let shared = UITestFakeDiscoveryService(hold: uiTestHold)

    /// `UITEST_SCAN_HOLD_SECONDS=n` keeps each scan running for n seconds, so a test can see what
    /// the app shows while one runs (#722).
    private static var uiTestHold: Duration {
        #if DEBUG
        if UITestBootstrap.isUITesting, let seconds = ProcessInfo.processInfo.environment["UITEST_SCAN_HOLD_SECONDS"].flatMap(Double.init) {
            return .seconds(seconds)
        }
        #endif
        return .milliseconds(300)
    }

    func cachedDevices(for profile: NetworkProfile?) -> [DiscoveredDevice] {
        discoveredDevices
    }

    func scanNetwork(subnet: String? = nil) async {
        await scan()
    }

    func scanNetwork(profile: NetworkProfile?) async {
        // Under `UITEST_NETWORK_MOVE`, refused by the real discovery's own rule (#919).
        lastScanLackedNetwork = UITestNetworkMove.isEnabled
            && DeviceDiscoveryService.lacksNetwork(for: profile, interfaces: UITestNetworkMove.networks.map { ($0.interfaceName, $0.ipAddress) })
        guard !lastScanLackedNetwork else { return }
        await scan()
    }

    func stopScan() {
        isScanning = false
        scanPhase = .idle
    }

    private func scan() async {
        guard !isScanning else { return }
        let isReplacement = ScanRecovery.shared.takeReplacementFlag()
        // No network named: the fixture's network is fixed, so only path updates invalidate it.
        let token = joinClock.token(for: nil)
        isScanning = true
        scanPhase = .arpScan
        scanProgress = 0
        try? await Task.sleep(for: hold)
        #if DEBUG
        // UITEST_SCAN_PATH_CHANGE=1: the network path changes while every scan but a replacement
        // runs (#628), so a test sees scans dropped and only the replacement save.
        if UITestBootstrap.isUITesting, ProcessInfo.processInfo.environment["UITEST_SCAN_PATH_CHANGE"] == "1", !isReplacement {
            joinClock.generation.advance()
        }
        #endif
        // Dropped as the real discovery drops it: nothing published, one replacement scheduled.
        guard joinClock.isCurrent(token) else {
            droppedScanCount += 1
            scanPhase = .idle
            isScanning = false
            ScanRecovery.shared.scanDropped(nil)
            return
        }
        scans += 1
        // #582: later scans can miss a device, so it goes offline after the grace policy.
        discoveredDevices = devices().filter { scans == 1 || !UITestBootstrap.dropsLastDeviceAfterFirstScan || $0.hostname != "uitest-device-4" }
        completedScanToken = token
        lastScanDate = Date()
        scanProgress = 1
        scanPhase = .idle
        isScanning = false
    }
}

// MARK: - Name lookup on a device's page (#1058)

extension UITestBootstrap {
    /// Under `UITEST_FAKE_DEVICES=1` (Debug builds), a device's page asks no DNS server for its name:
    /// it gets `UITEST_RESOLVED_NAME`, or no name without it. Nil otherwise: the real lookup.
    static var nameResolver: (any DeviceNameResolverProtocol)? {
        #if DEBUG
        guard UITestFakeDeviceFeed.isEnabled else { return nil }
        return UITestNameResolver(name: ProcessInfo.processInfo.environment["UITEST_RESOLVED_NAME"])
        #else
        return nil
        #endif
    }
}

#if DEBUG
struct UITestNameResolver: DeviceNameResolverProtocol {
    let name: String?

    func resolve(ipAddress _: String) async -> String? { name }
}
#endif

#if DEBUG
/// A fixed network path, so a test doesn't read the test host's (#722). `UITEST_OFFLINE=1` gives the
/// app no path, which the simulator can't otherwise show; `UITEST_WIFI=1` a connected Wi-Fi one.
@MainActor
final class UITestNetworkMonitor: NetworkMonitorServiceProtocol {
    /// The monitor the launch environment asks for, or nil for the real one. Offline wins.
    static var requested: UITestNetworkMonitor? {
        guard UITestBootstrap.isUITesting else { return nil }
        let environment = ProcessInfo.processInfo.environment
        if environment["UITEST_OFFLINE"] == "1" { return UITestNetworkMonitor(connectionType: .none) }
        if environment["UITEST_WIFI"] == "1" { return UITestNetworkMonitor(connectionType: .wifi) }
        return nil
    }

    let connectionType: ConnectionType
    let isExpensive = false
    let isConstrained = false
    var isConnected: Bool { connectionType != .none }
    var statusText: String { isConnected ? connectionType.displayName : "No Connection" }

    private init(connectionType: ConnectionType) {
        self.connectionType = connectionType
    }

    func startMonitoring() {}
    func stopMonitoring() {}
}
#endif

// MARK: - Scan deadline fixture (#825)

@MainActor
extension UITestBootstrap {
    static var usesScanDeadlineFixture: Bool {
        #if DEBUG
        isUITesting && ProcessInfo.processInfo.environment["UITEST_SCAN_DEADLINE"] == "1"
        #else
        false
        #endif
    }

    /// Keep the real discovery service and its deadlines. Replace network traffic and hold
    /// the PTR callback longer than the scan deadline, even if its task was cancelled.
    static var scanDeadlineDiscovery: (any DeviceDiscoveryServiceProtocol)? {
        #if DEBUG
        guard usesScanDeadlineFixture else { return nil }
        guard let defaults = UserDefaults(suiteName: "uitest-scan-deadline-\(UUID())") else {
            preconditionFailure("Could not create scan test defaults")
        }
        var nextHost = 20
        return DeviceDiscoveryService(
            userDefaults: defaults,
            joinClock: .shared,
            postScanDeadline: .seconds(8),
            enrich: { context, accumulator, _ in
                await HostnameIdentityPhase { _ in
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global().asyncAfter(deadline: .now() + 40) {
                            continuation.resume(returning: nil)
                        }
                    }
                }.execute(context: context, accumulator: accumulator) { _ in }
            },
            pipelineFactory: { _, _ in
                let phase = ScanDeadlineFixturePhase(ipAddress: "192.0.2.\(nextHost)")
                nextHost += 1
                return ScanPipeline(steps: [.init(phases: [phase], concurrent: false)])
            }
        )
        #else
        return nil
        #endif
    }

    #if DEBUG
    private struct ScanDeadlineFixturePhase: ScanPhase {
        let id: ScanPhaseID = .arp
        let displayName = "Fixture scan"
        let weight = 1.0
        let ipAddress: String

        func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            await accumulator.upsert(DiscoveredDevice(
                ipAddress: ipAddress, hostname: nil, vendor: nil, macAddress: nil,
                latency: nil, discoveredAt: Date(), source: .local
            ))
            await onProgress(1)
        }
    }
    #endif
}

// MARK: - The Bonjour tool's search (#1063)

extension UITestBootstrap {
    /// Under `UITEST_FAKE_DEVICES=1` (Debug builds), the Bonjour tool finds one made-up printer, or
    /// nothing with `UITEST_NO_BONJOUR=1`. Nil otherwise: the tool searches the real network.
    static var bonjourService: (any BonjourDiscoveryServiceProtocol)? {
        #if DEBUG
        return UITestFakeDeviceFeed.isEnabled ? UITestBonjourService() : nil
        #else
        return nil
        #endif
    }
}

#if DEBUG
@MainActor
final class UITestBonjourService: BonjourDiscoveryServiceProtocol {
    private(set) var discoveredServices: [BonjourService] = []
    private(set) var isDiscovering = false
    var isBrowseUsable: Bool { isDiscovering }

    func startDiscovery(serviceType _: String?) {
        let isEmpty = ProcessInfo.processInfo.environment["UITEST_NO_BONJOUR"] == "1"
        discoveredServices = isEmpty ? [] : [BonjourService(name: "uitest-printer", type: "_ipp._tcp", port: 631)]
        isDiscovering = true
    }

    func stopDiscovery() { isDiscovering = false }
    func browsersStarted() async -> Bool { isDiscovering }
    func discoveryStream(serviceType _: String?) -> AsyncStream<BonjourService> { AsyncStream { $0.finish() } }
    func resolveService(_ service: BonjourService) async -> BonjourService? { service }
}
#endif

// MARK: - A move to another network (#1125)

/// `UITEST_NETWORK_MOVE=1` with the fixture devices (Debug builds): the app starts on a made-up network that
/// has them, and is on another one, without them, once it has been in the background. With `lost` it is then on
/// none, and on cellular from the second time (#919).
@MainActor
enum UITestNetworkMove {
    static let isEnabled: Bool = {
        #if DEBUG
        return UITestFakeDeviceFeed.isEnabled && (losesWiFi || ProcessInfo.processInfo.environment["UITEST_NETWORK_MOVE"] == "1")
        #else
        return false
        #endif
    }()

    private static let losesWiFi = ProcessInfo.processInfo.environment["UITEST_NETWORK_MOVE"] == "lost"

    /// The fixture's own network-change counter, which its public IP service also gets: the app's shared one
    /// would drop a scan that is running (#628).
    nonisolated static let changes = JoinGeneration()
    nonisolated static var hasMoved: Bool { changes.value > 0 }
    /// Shared by the managers like the app's settings, but never the app's own.
    private static let defaults = UserDefaults(suiteName: "uitest-network-move-\(UUID())")

    /// A new manager for each caller, as in the app: with one for the sidebar and the monitor, the sidebar
    /// would follow the move even if it never refreshed. Nil for the real networks.
    static var manager: NetworkProfileManager? {
        guard isEnabled, let defaults else { return nil }
        return NetworkProfileManager(userDefaults: defaults) { MainActor.assumeIsolated { networks } }
    }

    /// The change monitor, which UI tests otherwise don't have. It hears no real path update and scans nothing.
    static func monitor() -> LocalNetworkChangeMonitor? {
        guard let manager else { return nil }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            changes.advance()
        }
        return LocalNetworkChangeMonitor(profileManager: manager, pathEvents: AsyncStream { $0.finish() }) { _ in }
    }

    static var networks: [NetworkProfile] { losesWiFi && changes.value == 1 ? [] : [network] }

    /// 192.0.2.0/24, then 198.51.100.0/24. The manager keeps the first ID it sees for each.
    private static var network: NetworkProfile {
        let start: UInt32 = hasMoved ? 0xC633_6400 : 0xC000_0200
        let isCellular = hasMoved && losesWiFi
        return NetworkProfile(
            id: hasMoved ? UUID() : UITestBootstrap.networkProfileID, interfaceName: isCellular ? "pdp_ip0" : "en0",
            ipAddress: NetworkUtilities.uint32ToIPv4(start + 20),
            network: .init(networkAddress: start, broadcastAddress: start + 255, interfaceAddress: start + 20, netmask: 0xFFFF_FF00),
            connectionType: isCellular ? .cellular : .wifi, name: "UI Test Network", gatewayIP: NetworkUtilities.uint32ToIPv4(start + 1),
            subnet: "\(NetworkUtilities.uint32ToIPv4(start))/24", isLocal: true, discoveryMethod: .auto
        )
    }
}
