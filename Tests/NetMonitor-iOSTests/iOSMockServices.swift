import CoreLocation
import Foundation
import os
import NetMonitorCore
import NetworkScanKit

// MARK: - Test Waiting Helper

/// Polls `condition` every 10 ms until it returns `true` or `timeout` elapses.
///
/// Use instead of `Task.sleep(for: .milliseconds(N))` when waiting for ViewModel
/// state changes on the main actor. Fixed delays are flaky under parallel load.
@MainActor
func waitUntil(_ condition: @MainActor () -> Bool, timeout: Duration = .seconds(2)) async {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !condition() {
        guard ContinuousClock.now < deadline else { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// A value a test changes under a `@Sendable` closure the code under test holds.
final class Shifting<Value: Sendable>: Sendable {
    private let box: OSAllocatedUnfairLock<Value>

    init(_ value: Value) {
        box = OSAllocatedUnfairLock(initialState: value)
    }

    var value: Value {
        get { box.withLock { $0 } }
        set { box.withLock { $0 = newValue } }
    }
}

/// Waits for `count` signals; false if they have not all arrived within the timeout.
func received(_ count: Int, from signals: AsyncStream<Void>, timeout: Duration = .seconds(2)) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            var seen = 0
            for await _ in signals {
                seen += 1
                if seen == count { return true }
            }
            return false
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return false
        }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
    }
}

// MARK: - Mock Ping Service

final class MockPingService: PingServiceProtocol, @unchecked Sendable {
    var mockResults: [PingResult] = []
    var mockStatistics: PingStatistics?
    var pingCallCount = 0
    var stopCallCount = 0
    /// The stream yields nothing and stays open, as a probe still waiting for its reply does.
    var holdsStreamOpen = false
    /// One signal as each probe starts, for a test that must wait for one from another task.
    let probeStarts = AsyncStream<Void>.makeStream()
    /// The held probes, by the number of the `ping` call that started each (1 is the first).
    private let held = OSAllocatedUnfairLock(initialState: [Int: AsyncStream<PingResult>.Continuation]())

    /// Lets every held probe answer with `mockResults` and end.
    func finishHeldStreams() {
        held.withLock { $0.keys.sorted() }.forEach(finishHeldStream)
    }

    /// Lets the held probe that the `call`th `ping` started answer with `mockResults` and end.
    func finishHeldStream(_ call: Int) {
        guard let probe = held.withLock({ $0.removeValue(forKey: call) }) else { return }
        mockResults.forEach { probe.yield($0) }
        probe.finish()
    }

    func ping(host: String, count: Int, timeout: TimeInterval) async -> AsyncStream<PingResult> {
        pingCallCount += 1
        let call = pingCallCount
        let results = mockResults
        if holdsStreamOpen {
            // Held before the start is signalled, so a test that waits for the start can end it.
            let stream = AsyncStream<PingResult> { probe in held.withLock { $0[call] = probe } }
            probeStarts.continuation.yield()
            return stream
        }
        probeStarts.continuation.yield()
        return AsyncStream { continuation in
            for result in results { continuation.yield(result) }
            continuation.finish()
        }
    }

    func stop() async { stopCallCount += 1 }

    func calculateStatistics(_ results: [PingResult], requestedCount: Int?) async -> PingStatistics? {
        return mockStatistics
    }
}

// MARK: - Mock Traceroute Service

final class MockTracerouteService: TracerouteServiceProtocol, @unchecked Sendable {
    var mockHops: [TracerouteHop] = []
    var traceCallCount = 0
    var stopCallCount = 0

    func trace(host: String, maxHops: Int?, timeout: TimeInterval?) async -> AsyncStream<TracerouteHop> {
        traceCallCount += 1
        let hops = mockHops
        return AsyncStream { continuation in
            for hop in hops { continuation.yield(hop) }
            continuation.finish()
        }
    }

    func stop() async { stopCallCount += 1 }
}

// MARK: - Mock DNS Lookup Service

@MainActor
final class MockDNSLookupService: DNSLookupServiceProtocol {
    var isLoading: Bool = false
    var lastError: String? = nil
    var mockResult: DNSQueryResult?
    var mockAllResult: DNSQueryResult?

    func lookup(domain: String, recordType: DNSRecordType, server: String?) async -> DNSQueryResult? {
        return mockResult
    }

    func lookupAll(domain: String, server: String?) async -> DNSQueryResult? {
        return mockAllResult ?? mockResult
    }
}

// MARK: - Mock WHOIS Service

final class MockWHOISService: WHOISServiceProtocol, @unchecked Sendable {
    var mockResult: WHOISResult?
    var shouldThrow = false
    var thrownError: Error = URLError(.badServerResponse)

    func lookup(query: String) async throws -> WHOISResult {
        if shouldThrow {
            throw thrownError
        }
        return mockResult ?? WHOISResult(query: query, rawData: "")
    }
}

// MARK: - Mock Wake on LAN Service

@MainActor
final class MockWakeOnLANService: WakeOnLANServiceProtocol {
    var isSending: Bool = false
    var lastResult: WakeOnLANResult? = nil
    var lastError: String? = nil
    var shouldSucceed = true
    /// Every MAC a wake packet was sent to, in order.
    private(set) var wokenMACs: [String] = []

    func wake(macAddress: String, broadcastAddress: String, port: UInt16) async -> Bool {
        wokenMACs.append(macAddress)
        lastResult = WakeOnLANResult(
            macAddress: macAddress,
            success: shouldSucceed,
            error: shouldSucceed ? nil : "Mock error"
        )
        if !shouldSucceed {
            lastError = "Mock error"
        }
        return shouldSucceed
    }
}

// MARK: - Mock Port Scanner Service

final class MockPortScannerService: PortScannerServiceProtocol, @unchecked Sendable {
    var mockResults: [PortScanResult] = []
    var stopCallCount = 0
    /// The ports the last scan was asked to probe.
    private(set) var scannedPorts: [Int] = []
    /// Every host a scan was asked to probe, in order.
    private(set) var scannedHosts: [String] = []
    /// Runs while a scan is under way, such as a path update (#628).
    var duringScan: (() -> Void)?

    func scan(host: String, ports: [Int], timeout: TimeInterval) async -> AsyncStream<PortScanResult> {
        duringScan?()
        scannedPorts = ports
        scannedHosts.append(host)
        let results = mockResults
        return AsyncStream { continuation in
            for result in results { continuation.yield(result) }
            continuation.finish()
        }
    }

    func stop() async { stopCallCount += 1 }
}

// MARK: - Mock Bonjour Discovery Service

@MainActor
final class MockBonjourDiscoveryService: BonjourDiscoveryServiceProtocol, @unchecked Sendable {
    var discoveredServices: [BonjourService] = []
    var isDiscovering: Bool = false
    var startCallCount = 0
    var stopCallCount = 0
    var mockStreamServices: [BonjourService] = []

    func discoveryStream(serviceType: String?) -> AsyncStream<BonjourService> {
        let services = mockStreamServices
        return AsyncStream { continuation in
            for service in services { continuation.yield(service) }
            continuation.finish()
        }
    }

    func startDiscovery(serviceType: String?) {
        startCallCount += 1
        isDiscovering = true
    }

    func stopDiscovery() {
        stopCallCount += 1
        isDiscovering = false
    }

    nonisolated func resolveService(_ service: BonjourService) async -> BonjourService? {
        return service
    }
}

// MARK: - Mock Speed Test Service

@MainActor
final class MockSpeedTestService: SpeedTestServiceProtocol, @unchecked Sendable {
    var downloadSpeed: Double = 0
    var uploadSpeed: Double = 0
    var peakDownloadSpeed: Double = 0
    var peakUploadSpeed: Double = 0
    var latency: Double = 0
    var jitter: Double = 0
    var progress: Double = 0
    var phase: SpeedTestPhase = .idle
    var isRunning: Bool = false
    var errorMessage: String? = nil
    var duration: TimeInterval = 5.0
    var selectedServer: SpeedTestServer? = nil
    var mockResult: SpeedTestData?
    var shouldThrow = false
    var stopCallCount = 0

    func startTest() async throws -> SpeedTestData {
        if shouldThrow {
            throw URLError(.notConnectedToInternet)
        }
        return mockResult ?? SpeedTestData(downloadSpeed: 100, uploadSpeed: 50, latency: 20)
    }

    func stopTest() {
        isRunning = false
        phase = .idle
        stopCallCount += 1
    }
}

// MARK: - Mock Network Monitor Service

@MainActor
final class MockNetworkMonitorService: NetworkMonitorServiceProtocol {
    var isConnected: Bool = true
    var connectionType: ConnectionType = .wifi
    var isExpensive: Bool = false
    var isConstrained: Bool = false
    var statusText: String = "Connected via Wi-Fi"

    func startMonitoring() {}
    func stopMonitoring() {}
}

// MARK: - Mock WiFi Info Service

@MainActor
final class MockWiFiInfoService: WiFiInfoServiceProtocol, @unchecked Sendable {
    var currentWiFi: WiFiInfo? = nil
    var isLocationAuthorized: Bool = true
    var authorizationStatus: CLAuthorizationStatus = .authorizedWhenInUse
    var refreshCallCount = 0

    func requestLocationPermission() {}
    func refreshWiFiInfo() { refreshCallCount += 1 }
    func fetchCurrentWiFi() async -> WiFiInfo? { currentWiFi }
}

// MARK: - Mock Gateway Service

@MainActor
final class MockGatewayService: GatewayServiceProtocol {
    var gateway: GatewayInfo? = nil
    /// The address in `gateway` is only a guess: the routing table named no gateway.
    var isGuess = false
    /// nil until a detection has run, as the real service. Then a `gateway` counts as the
    /// routed one unless `isGuess`; none is an unavailable lookup.
    var detection: GatewayDetection? {
        guard detectCallCount > 0 else { return nil }
        return isGuess ? .unavailable(guess: gateway) : gateway.map { .routed($0) } ?? .unavailable(guess: nil)
    }

    var isLoading: Bool = false
    var latencyHistory: [Double] = []
    var detectCallCount = 0
    /// Runs while a detection is under way, before it returns.
    var onDetect: (@MainActor () async -> Void)?

    @discardableResult
    func detectGateway() async -> GatewayDetection? {
        detectCallCount += 1
        await onDetect?()
        return detection
    }
}

// MARK: - Mock Public IP Service

@MainActor
final class MockPublicIPService: PublicIPServiceProtocol {
    var ispInfo: ISPInfo? = nil
    var isLoading: Bool = false
    var fetchCallCount = 0
    /// Awaited inside each fetch: a test holds a refresh open with it.
    var onFetch: (@MainActor () async -> Void)?

    func fetchPublicIP(forceRefresh: Bool) async {
        fetchCallCount += 1
        await onFetch?()
    }
}

// MARK: - Mock Device Discovery Service

@MainActor
final class MockDeviceDiscoveryService: DeviceDiscoveryServiceProtocol, @unchecked Sendable {
    var discoveredDevices: [DiscoveredDevice] = []
    var isScanning: Bool = false
    var scanProgress: Double = 0.0
    var scanPhase: ScanDisplayPhase = .idle
    var lastScanDate: Date? = nil
    /// The last finished scan's list, when a test sets one apart from `discoveredDevices` (a
    /// running or stopped scan's progress); otherwise the two are the same.
    var completedDevices: [DiscoveredDevice]?
    var completedScanDevices: [DiscoveredDevice] { completedDevices ?? discoveredDevices }
    /// The token the finished scan started with (#628); launch-time by default, as above.
    var completedScanToken: JoinToken? = JoinToken(generation: 0, networkID: nil)
    /// The token `discoveredDevices` was observed under (#628): by default a launch-time one, current
    /// on a test's own clock (`NetworkJoinClock.forTests`); nil tests the closed default.
    var discoveredDevicesToken: JoinToken? = JoinToken(generation: 0, networkID: nil)
    /// Scans dropped so far (#628); `dropsNextScan` makes the next `scanNetwork` one of them.
    var droppedScanCount = 0
    var dropsNextScan = false
    /// What `lastScanIsCurrent` answers (#628).
    var lastScanIsCurrent = true
    /// The tokens `retractScan` was asked to retract (#628).
    private(set) var retracted: [JoinToken] = []

    func retractScan(_ token: JoinToken) -> Bool {
        retracted.append(token)
        return true
    }

    var scanCallCount = 0
    var lastScannedSubnet: String? = nil
    var lastScannedProfile: NetMonitorCore.NetworkProfile? = nil

    func scanNetwork(subnet: String?) async {
        scanCallCount += 1
        lastScannedSubnet = subnet
        dropIfAsked()
    }

    func scanNetwork(profile: NetMonitorCore.NetworkProfile?) async {
        scanCallCount += 1
        lastScannedProfile = profile
        dropIfAsked()
    }

    private func dropIfAsked() {
        guard dropsNextScan else { return }
        dropsNextScan = false
        droppedScanCount += 1
    }

    func cachedDevices(for profile: NetMonitorCore.NetworkProfile?) -> [DiscoveredDevice] {
        discoveredDevices
    }

    func stopScan() {}
}

// MARK: - Mock Mac Connection Service

@MainActor
final class MockMacConnectionService: MacConnectionServiceProtocol {
    var connectionState: MacConnectionState = .disconnected
    var lastDeviceList: DeviceListPayload? = nil
    var lastDeviceListReceivedAt: Date?
    var connectedMacName: String? = nil
    var isBrowsing: Bool = false
    var discoveredMacs: [DiscoveredMac] = []
    var linkPath: CompanionLinkPath?

    func send(command: CommandPayload) async {}
}

// MARK: - Mock Heatmap Service

/// Deterministic ``HeatmapServiceProtocol`` stub for ViewModel tests. Returns a
/// `MeasurementPoint` echoing the requested coordinates with configurable
/// `rssi` / `ssid` / `bssid` so tests can assert that the VM appended a point
/// whose values came from the service rather than a fallback path.
final class MockHeatmapService: HeatmapServiceProtocol, @unchecked Sendable {
    var rssi: Int = -50
    var ssid: String? = "MockNet"
    var bssid: String? = nil
    var downloadSpeed: Double?
    var uploadSpeed: Double?
    var latency: Double?

    private(set) var measureCallCount = 0
    private(set) var activeMeasureCallCount = 0
    private(set) var lastCoordinates: (x: Double, y: Double)?

    func takeMeasurement(at floorPlanX: Double, floorPlanY: Double) async -> MeasurementPoint {
        measureCallCount += 1
        lastCoordinates = (floorPlanX, floorPlanY)
        return MeasurementPoint(
            floorPlanX: floorPlanX,
            floorPlanY: floorPlanY,
            rssi: rssi,
            ssid: ssid,
            bssid: bssid
        )
    }

    func takeActiveMeasurement(at floorPlanX: Double, floorPlanY: Double) async -> MeasurementPoint {
        activeMeasureCallCount += 1
        lastCoordinates = (floorPlanX, floorPlanY)
        return MeasurementPoint(
            floorPlanX: floorPlanX,
            floorPlanY: floorPlanY,
            rssi: rssi,
            ssid: ssid,
            bssid: bssid,
            downloadSpeed: downloadSpeed,
            uploadSpeed: uploadSpeed,
            latency: latency
        )
    }

    func startContinuousMeasurement(interval: TimeInterval) async -> AsyncStream<MeasurementPoint> {
        AsyncStream { continuation in continuation.finish() }
    }

    func stopContinuousMeasurement() async {}
}

@MainActor
extension NetworkJoinClock {
    /// A clock of the test's own (#628): the shared one counts the host's real path updates, which
    /// would refuse a test's writes at random.
    static var forTests: NetworkJoinClock {
        let clock = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        // The network check fails closed until set; a test's networks all count.
        clock.networkIsCurrent = { _ in true }
        return clock
    }
}
