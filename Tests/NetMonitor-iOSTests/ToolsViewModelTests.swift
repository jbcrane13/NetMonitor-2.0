import Testing
import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore
import NetworkScanKit

@MainActor
struct ToolsViewModelTests {

    func makeVM(
        pingService: MockPingService = MockPingService(),
        portScannerService: MockPortScannerService = MockPortScannerService(),
        dnsLookupService: MockDNSLookupService = MockDNSLookupService(),
        wakeOnLANService: MockWakeOnLANService = MockWakeOnLANService(),
        deviceDiscovery: MockDeviceDiscoveryService = MockDeviceDiscoveryService(),
        gatewayService: MockGatewayService = MockGatewayService(),
        activityLog: ToolActivityLog = .shared
    ) -> ToolsViewModel {
        ToolsViewModel(
            pingService: pingService,
            portScannerService: portScannerService,
            dnsLookupService: dnsLookupService,
            wakeOnLANService: wakeOnLANService,
            deviceDiscoveryService: deviceDiscovery,
            gatewayService: gatewayService,
            activityLog: activityLog
        )
    }

    @Test func initialState() {
        let vm = makeVM()
        #expect(vm.isPingRunning == false)
        #expect(vm.isPortScanRunning == false)
        #expect(vm.currentPingResults.isEmpty)
        #expect(vm.currentPortScanResults.isEmpty)
        #expect(vm.lastGatewayResult == nil)
    }

    @Test func isScanningDelegatesToDiscoveryService() {
        let discovery = MockDeviceDiscoveryService()
        discovery.isScanning = true
        let vm = makeVM(deviceDiscovery: discovery)
        #expect(vm.isScanning == true)
    }

    @Test func isScanningFalseWhenServiceNotScanning() {
        let discovery = MockDeviceDiscoveryService()
        discovery.isScanning = false
        let vm = makeVM(deviceDiscovery: discovery)
        #expect(vm.isScanning == false)
    }

    @Test func runDNSLookupReturnsNilOnFailure() async {
        let dnsService = MockDNSLookupService()
        dnsService.mockResult = nil
        let vm = makeVM(dnsLookupService: dnsService)
        let result = await vm.runDNSLookup(domain: "nonexistent.invalid")
        #expect(result == nil)
    }

    @Test func runDNSLookupReturnsResultOnSuccess() async {
        let dnsService = MockDNSLookupService()
        dnsService.mockResult = DNSQueryResult(
            domain: "example.com", server: "8.8.8.8", queryType: .a, records: [], queryTime: 5
        )
        let vm = makeVM(dnsLookupService: dnsService)
        let result = await vm.runDNSLookup(domain: "example.com")
        #expect(result != nil)
    }

    @Test func sendWakeOnLANSuccessReturnsTrue() async {
        let wolService = MockWakeOnLANService()
        wolService.shouldSucceed = true
        let vm = makeVM(wakeOnLANService: wolService)
        let success = await vm.sendWakeOnLAN(macAddress: "AA:BB:CC:DD:EE:FF")
        #expect(success == true)
    }

    @Test func sendWakeOnLANFailureReturnsFalse() async {
        let wolService = MockWakeOnLANService()
        wolService.shouldSucceed = false
        let vm = makeVM(wakeOnLANService: wolService)
        let success = await vm.sendWakeOnLAN(macAddress: "AA:BB:CC:DD:EE:FF")
        #expect(success == false)
    }

    @Test func clearActivityClearsRecentResults() {
        let vm = makeVM()
        vm.clearActivity()
        #expect(vm.recentResults.isEmpty)
    }

    // MARK: - runPing

    @Test func runPingAccumulatesResultsFromStream() async {
        let pingService = MockPingService()
        pingService.mockResults = [
            PingResult(sequence: 1, host: "8.8.8.8", ttl: 64, time: 10.0, isTimeout: false),
            PingResult(sequence: 2, host: "8.8.8.8", ttl: 64, time: 12.0, isTimeout: false)
        ]
        pingService.mockStatistics = PingStatistics(
            host: "8.8.8.8", transmitted: 2, received: 2,
            packetLoss: 0, minTime: 10, maxTime: 12, avgTime: 11, stdDev: nil
        )
        let vm = makeVM(pingService: pingService)
        await vm.runPing(host: "8.8.8.8", count: 2)
        #expect(vm.currentPingResults.count == 2)
        #expect(vm.isPingRunning == false)
    }

    @Test func runPingIsNotRunningAfterCompletion() async {
        let pingService = MockPingService()
        pingService.mockResults = []
        let vm = makeVM(pingService: pingService)
        await vm.runPing(host: "127.0.0.1", count: 1)
        #expect(vm.isPingRunning == false)
    }

    @Test func runPingGuardsPreventsReentry() async throws {
        let pingService = MockPingService()
        let gate = AsyncStream.makeStream(of: Void.self)
        pingService.firstPingGate = gate.stream
        defer { gate.continuation.finish() } // An early failure must not leave the first ping held.
        let vm = makeVM(pingService: pingService)
        // The first ping is held open, so the second call comes while it runs (#1166).
        let first = Task { await vm.runPing(host: "192.0.2.7") }
        await waitUntil({ pingService.pingCallCount == 1 }, timeout: stallTolerance)
        // Stop here if it never started: the second call would become the held first ping.
        try #require(pingService.pingCallCount == 1)
        await vm.runPing(host: "192.0.2.7")
        // Only one ping call made (the second is dropped by the guard)
        #expect(pingService.pingCallCount == 1)
        gate.continuation.finish()
        await first.value
    }

    @Test func stopPingDelegatesToService() async {
        let pingService = MockPingService()
        let vm = makeVM(pingService: pingService)
        await vm.stopPing()
        #expect(pingService.stopCallCount == 1)
    }

    // MARK: - runPortScan

    @Test func runPortScanOnlyStoresOpenPorts() async {
        let portScanner = MockPortScannerService()
        portScanner.mockResults = [
            PortScanResult(port: 22, state: .open),
            PortScanResult(port: 80, state: .closed),
            PortScanResult(port: 443, state: .open),
            PortScanResult(port: 8080, state: .closed)
        ]
        let vm = makeVM(portScannerService: portScanner)
        await vm.runPortScan(host: "192.168.1.1", ports: [22, 80, 443, 8080])
        #expect(vm.currentPortScanResults.count == 2)
        #expect(vm.currentPortScanResults.allSatisfy { $0.state == .open })
        #expect(vm.isPortScanRunning == false)
    }

    @Test func runPortScanWithNoOpenPortsYieldsEmptyResults() async {
        let portScanner = MockPortScannerService()
        portScanner.mockResults = [
            PortScanResult(port: 22, state: .closed),
            PortScanResult(port: 80, state: .closed)
        ]
        let vm = makeVM(portScannerService: portScanner)
        await vm.runPortScan(host: "192.168.1.1", ports: [22, 80])
        #expect(vm.currentPortScanResults.isEmpty)
    }

    @Test func stopPortScanDelegatesToService() async {
        let portScanner = MockPortScannerService()
        let vm = makeVM(portScannerService: portScanner)
        await vm.stopPortScan()
        #expect(portScanner.stopCallCount == 1)
    }

    // MARK: - runNetworkScan

    @Test func runNetworkScanCallsDiscoveryService() async {
        let discovery = MockDeviceDiscoveryService()
        let vm = makeVM(deviceDiscovery: discovery)
        await vm.runNetworkScan()
        #expect(discovery.scanCallCount == 1)
    }

    /// #628 (lead verification on #633): a dropped scan, at publish or after it, leaves no trace:
    /// no "N devices" activity and no review-prompt count.
    @Test func aDroppedScanLeavesNoActivityOrReviewCount() async throws {
        for dropsAtPublish in [true, false] {
            let discovery = MockDeviceDiscoveryService()
            discovery.discoveredDevices = [DiscoveredDevice(
                ipAddress: "192.168.1.20", hostname: nil, vendor: nil, macAddress: nil, latency: 3, discoveredAt: Date(), source: .local
            )]
            discovery.dropsNextScan = dropsAtPublish
            discovery.lastScanIsCurrent = dropsAtPublish
            let log = ToolActivityLog()
            let defaults = try #require(UserDefaults(suiteName: "tools-drop-\(UUID().uuidString)"))
            let vm = ToolsViewModel(
                deviceDiscoveryService: discovery, activityLog: log,
                reviewPrompt: ReviewPromptPolicy(defaults: defaults, requestReview: { false }), currentNetwork: { nil }
            )
            await vm.runNetworkScan()
            #expect(log.entries.isEmpty, "dropped at publish: \(dropsAtPublish)")
            #expect(defaults.integer(forKey: "reviewPrompt_completedScanCount") == 0)
        }
    }

    /// #777: the user tapped Scan, so the refusal is said; the old list is not logged as a new scan.
    @Test func aScanWithNoLocalNetworkIsLoggedAsNothingScanned() async throws {
        let discovery = MockDeviceDiscoveryService()
        discovery.lastScanLackedNetwork = true
        discovery.lastScanIsCurrent = false
        let log = ToolActivityLog()
        let defaults = try #require(UserDefaults(suiteName: "tools-nonetwork-\(UUID().uuidString)"))
        let vm = ToolsViewModel(
            deviceDiscoveryService: discovery, activityLog: log,
            reviewPrompt: ReviewPromptPolicy(defaults: defaults, requestReview: { false }), currentNetwork: { nil }
        )
        await vm.runNetworkScan()
        #expect(log.entries.map(\.result) == ["No local network"])
        #expect(log.entries.map(\.success) == [false])
        #expect(defaults.integer(forKey: "reviewPrompt_completedScanCount") == 0)
    }

    // MARK: - pingGateway

    @Test func pingGatewaySetsLastResultWhenGatewayFound() async {
        let gatewayService = MockGatewayService()
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1")
        let vm = makeVM(gatewayService: gatewayService)
        await vm.pingGateway()
        #expect(vm.lastGatewayResult != nil)
        #expect(vm.lastGatewayResult?.contains("192.168.1.1") == true)
    }

    /// #783: each outcome is reported as what it is, on screen and in Recent Activity.
    @Test(arguments: [
        (GatewayInfo(ipAddress: "192.168.1.1", latency: 4), "192.168.1.1 • 4 ms", "4 ms", true, true),
        (GatewayInfo(ipAddress: "192.168.1.1"), "192.168.1.1 • No reply", "No reply", false, false),
        (
            GatewayInfo(ipAddress: "192.168.1.1", latency: 4, isAssumed: true),
            "192.168.1.1 (guessed) • 4 ms", "4 ms (guessed gateway)", true, false
        ),
        (
            GatewayInfo(ipAddress: "192.168.1.1", isAssumed: true),
            "192.168.1.1 (guessed) • No reply", "No reply (guessed gateway)", false, false
        )
    ])
    func pingGatewayReportsTheOutcome(gateway: GatewayInfo, shown: String, logged: String, success: Bool, confirmed: Bool) async {
        let gatewayService = MockGatewayService()
        gatewayService.gateway = gateway
        let vm = makeVM(gatewayService: gatewayService, activityLog: ToolActivityLog())
        await vm.pingGateway()
        #expect(vm.lastGatewayResult == shown)
        #expect(vm.recentResults.map(\.result) == [logged])
        #expect(vm.recentResults.map(\.success) == [success])
        #expect(vm.isGatewayConfirmed == confirmed)
    }

    @Test func pingGatewaySetsNoGatewayMessageWhenNoneFound() async {
        let gatewayService = MockGatewayService()
        gatewayService.gateway = nil
        let vm = makeVM(gatewayService: gatewayService)
        await vm.pingGateway()
        #expect(vm.lastGatewayResult == "No gateway found")
    }

    @Test func pingGatewayCallsDetectGateway() async {
        let gatewayService = MockGatewayService()
        let vm = makeVM(gatewayService: gatewayService)
        await vm.pingGateway()
        #expect(gatewayService.detectCallCount == 1)
    }
}

/// #1228: the hotspot is a `bridge` interface and still counts here, unlike a virtual machine's on the Mac.
struct HotspotBridgeTests {
    @Test func theHotspotsBridgeIsALocalNetwork() {
        #expect(NetworkUtilities.hasLocalNetwork([(name: "bridge100", address: "172.20.10.1")]))
    }
}
