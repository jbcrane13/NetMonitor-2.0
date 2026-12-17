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

    @Test func runPingGuardsPreventsReentry() async {
        let pingService = MockPingService()
        pingService.mockResults = []
        let vm = makeVM(pingService: pingService)
        // Run twice concurrently — second call should no-op
        async let first: Void = vm.runPing(host: "8.8.8.8")
        async let second: Void = vm.runPing(host: "8.8.8.8")
        _ = await (first, second)
        // Only one ping call made (the second is dropped by the guard)
        #expect(pingService.pingCallCount == 1)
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

    // MARK: - pingGateway

    @Test func pingGatewaySetsLastResultWhenGatewayFound() async {
        let gatewayService = MockGatewayService()
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1")
        let vm = makeVM(gatewayService: gatewayService)
        await vm.pingGateway()
        #expect(vm.lastGatewayResult != nil)
        #expect(vm.lastGatewayResult?.contains("192.168.1.1") == true)
    }

    /// The routing table named no gateway and there is no address to guess from. The app
    /// could not detect one, which is not the same as there being none (#722).
    @Test func pingGatewaySaysItCouldNotDetectAGatewayWhenTheLookupIsUnavailable() async {
        let gatewayService = MockGatewayService()
        gatewayService.gateway = nil
        let vm = makeVM(gatewayService: gatewayService)
        await vm.pingGateway()
        #expect(vm.lastGatewayResult == "Could not detect gateway")
    }

    @Test func pingGatewayRecordsARouterThatAnsweredAsASuccess() async throws {
        let gatewayService = MockGatewayService()
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 12)
        let log = ToolActivityLog()
        let vm = makeVM(gatewayService: gatewayService, activityLog: log)
        await vm.pingGateway()
        #expect(vm.lastGatewayResult == "192.168.1.1 • 12 ms")
        #expect(vm.lastGatewayOutcome == .answered)
        let entry = try #require(log.entries.first)
        #expect(entry.target == "192.168.1.1")
        #expect(entry.success)
    }

    /// A router that did not answer was not reached: not "Connected", not a success.
    @Test func pingGatewayRecordsARouterThatDidNotAnswerAsATimeout() async throws {
        let gatewayService = MockGatewayService()
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: nil)
        let log = ToolActivityLog()
        let vm = makeVM(gatewayService: gatewayService, activityLog: log)
        await vm.pingGateway()
        #expect(vm.lastGatewayResult == "192.168.1.1 • timeout")
        // Not drawn in the colour of a success.
        #expect(vm.lastGatewayOutcome == .timedOut)
        let entry = try #require(log.entries.first)
        #expect(entry.result == "timeout")
        #expect(!entry.success)
    }

    /// The subnet's first host is only a guess at the router. Whether it answers or not, the
    /// tool has not pinged a gateway and does not record one.
    @Test(arguments: [12.0, nil])
    func pingGatewayDoesNotPresentAGuessedHostAsTheGateway(latency: Double?) async {
        let gatewayService = MockGatewayService()
        gatewayService.isGuess = true
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: latency)
        let log = ToolActivityLog()
        let vm = makeVM(gatewayService: gatewayService, activityLog: log)
        await vm.pingGateway()
        #expect(vm.lastGatewayResult == "Could not detect gateway")
        #expect(vm.lastGatewayOutcome == .undetected)
        #expect(log.entries.isEmpty)
    }

    /// Two taps on Ping Gateway overlap. `firstAnswers`/`secondAnswers` say which probe gets a
    /// reply; `secondFinishesFirst` is the order they end in. The tool shows and logs one
    /// result, the later tap's own, never the other tap's under its name.
    @Test(arguments: [
        (true, false, true), (true, false, false), (false, true, true), (false, true, false)
    ])
    func overlappingPingGatewayTapsLogOnlyTheLaterTapsOwnResult(firstAnswers: Bool, secondAnswers: Bool, secondFinishesFirst: Bool) async throws {
        let ping = MockPingService()
        ping.holdsStreamOpen = true
        let join = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        let gatewayService = GatewayService(
            pingService: ping, routedGateway: { "192.168.1.1" }, subnetGuess: { nil }, addresses: { "192.168.1.20/24" }, joinClock: join
        )
        let log = ToolActivityLog()
        let vm = ToolsViewModel(
            pingService: MockPingService(), portScannerService: MockPortScannerService(), dnsLookupService: MockDNSLookupService(),
            wakeOnLANService: MockWakeOnLANService(), deviceDiscoveryService: MockDeviceDiscoveryService(),
            gatewayService: gatewayService, activityLog: log
        )
        let first = Task { await vm.pingGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))
        let second = Task { await vm.pingGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))

        let reply = [PingResult(sequence: 1, host: "192.168.1.1", ttl: 64, time: 12, isTimeout: false)]
        for call in secondFinishesFirst ? [2, 1] : [1, 2] {
            ping.mockResults = (call == 1 ? firstAnswers : secondAnswers) ? reply : []
            ping.finishHeldStream(call)
            await (call == 1 ? first : second).value
        }

        #expect(log.entries.count == 1)
        let entry = try #require(log.entries.first)
        #expect(entry.success == secondAnswers)
        #expect(entry.result == (secondAnswers ? "12 ms" : "timeout"))
        #expect(vm.lastGatewayResult == "192.168.1.1 • \(secondAnswers ? "12 ms" : "timeout")")
        #expect(vm.lastGatewayOutcome == (secondAnswers ? .answered : .timedOut))
    }

}

extension ToolsViewModelTests {
    /// A tap whose probe is dropped (the phone joined a network while it was out) has measured
    /// nothing. The earlier tap's result, still held by the service, is not this tap's: the
    /// tool shows and logs nothing for it.
    @Test func aPingGatewayWhoseProbeIsDroppedReportsNothingOfItsOwn() async {
        let ping = MockPingService()
        ping.mockResults = [PingResult(sequence: 1, host: "192.168.1.1", ttl: 64, time: 12, isTimeout: false)]
        let join = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        let gatewayService = GatewayService(
            pingService: ping, routedGateway: { "192.168.1.1" }, subnetGuess: { nil }, addresses: { "192.168.1.20/24" }, joinClock: join
        )
        let log = ToolActivityLog()
        let vm = ToolsViewModel(
            pingService: MockPingService(), portScannerService: MockPortScannerService(), dnsLookupService: MockDNSLookupService(),
            wakeOnLANService: MockWakeOnLANService(), deviceDiscoveryService: MockDeviceDiscoveryService(),
            gatewayService: gatewayService, activityLog: log
        )
        await vm.pingGateway()
        #expect(vm.lastGatewayResult == "192.168.1.1 • 12 ms")
        #expect(log.entries.count == 1)

        ping.holdsStreamOpen = true
        let second = Task { await vm.pingGateway() }
        #expect(await received(2, from: ping.probeStarts.stream))
        join.noteResume()
        ping.mockResults = []
        ping.finishHeldStreams()
        await second.value
        #expect(log.entries.count == 1)
        #expect(vm.lastGatewayResult == nil)
        #expect(vm.lastGatewayOutcome == nil)
    }

    /// The same with no earlier result: a dropped probe is not "could not detect" either.
    @Test func aFirstPingGatewayWhoseProbeIsDroppedSaysNothing() async {
        let ping = MockPingService()
        ping.holdsStreamOpen = true
        let join = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        let gatewayService = GatewayService(
            pingService: ping, routedGateway: { "192.168.1.1" }, subnetGuess: { nil }, addresses: { "192.168.1.20/24" }, joinClock: join
        )
        let log = ToolActivityLog()
        let vm = ToolsViewModel(
            pingService: MockPingService(), portScannerService: MockPortScannerService(), dnsLookupService: MockDNSLookupService(),
            wakeOnLANService: MockWakeOnLANService(), deviceDiscoveryService: MockDeviceDiscoveryService(),
            gatewayService: gatewayService, activityLog: log
        )
        let tap = Task { await vm.pingGateway() }
        #expect(await received(1, from: ping.probeStarts.stream))
        join.noteResume()
        ping.finishHeldStreams()
        await tap.value
        #expect(log.entries.isEmpty)
        #expect(vm.lastGatewayResult == nil)
        #expect(vm.lastGatewayOutcome == nil)
    }

    /// A second tap whose probe is slow: the first tap's result comes down when the second
    /// starts, and the first tap's timer, which no longer clears anything, leaves the line
    /// empty until the second tap has a result of its own.
    @Test func aSlowSecondTapDoesNotLeaveTheFirstTapsResultUp() async throws {
        let ping = MockPingService()
        ping.mockResults = [PingResult(sequence: 1, host: "192.168.1.1", ttl: 64, time: 12, isTimeout: false)]
        let join = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        let gatewayService = GatewayService(
            pingService: ping, routedGateway: { "192.168.1.1" }, subnetGuess: { nil }, addresses: { "192.168.1.20/24" }, joinClock: join
        )
        // Each tap's result has its own lifetime; only the first tap's ends in this test.
        let (lifetime, endLifetime) = AsyncStream<Void>.makeStream()
        let (secondLifetime, endSecondLifetime) = AsyncStream<Void>.makeStream()
        defer { endSecondLifetime.finish() }
        let lifetimesStarted = Shifting(0)
        let vm = ToolsViewModel(
            pingService: MockPingService(), portScannerService: MockPortScannerService(), dnsLookupService: MockDNSLookupService(),
            wakeOnLANService: MockWakeOnLANService(), deviceDiscoveryService: MockDeviceDiscoveryService(),
            gatewayService: gatewayService, activityLog: ToolActivityLog(),
            gatewayResultLifetime: { [lifetimesStarted] in
                let mine = lifetimesStarted.value
                lifetimesStarted.value = mine + 1
                for await _ in mine == 0 ? lifetime : secondLifetime {}
            }
        )
        await vm.pingGateway()
        #expect(vm.lastGatewayResult == "192.168.1.1 • 12 ms")
        let firstTimer = try #require(vm.gatewayResultClearing)
        await waitUntil { lifetimesStarted.value == 1 }

        ping.holdsStreamOpen = true
        let second = Task { await vm.pingGateway() }
        #expect(await received(2, from: ping.probeStarts.stream))
        #expect(vm.lastGatewayResult == nil)
        #expect(vm.lastGatewayOutcome == nil)

        endLifetime.finish()
        await firstTimer.value
        #expect(vm.lastGatewayResult == nil)

        ping.mockResults = []
        ping.finishHeldStreams()
        await second.value
        #expect(vm.lastGatewayResult == "192.168.1.1 • timeout")
        #expect(vm.lastGatewayOutcome == .timedOut)
    }

    /// The result line comes down after a while. An earlier tap's timer must not take down a
    /// later tap's result.
    @Test func anEarlierTapsTimerDoesNotClearALaterTapsResult() async throws {
        let gatewayService = MockGatewayService()
        gatewayService.gateway = GatewayInfo(ipAddress: "192.168.1.1", latency: 12)
        let lifetimes = [AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream()]
        let started = Shifting(0)
        let vm = ToolsViewModel(
            pingService: MockPingService(), portScannerService: MockPortScannerService(), dnsLookupService: MockDNSLookupService(),
            wakeOnLANService: MockWakeOnLANService(), deviceDiscoveryService: MockDeviceDiscoveryService(),
            gatewayService: gatewayService, activityLog: ToolActivityLog(),
            gatewayResultLifetime: { [started] in
                let mine = started.value
                started.value = mine + 1
                for await _ in lifetimes[mine].stream {}
            }
        )
        await vm.pingGateway()
        let firstTimer = try #require(vm.gatewayResultClearing)
        await waitUntil { started.value == 1 }
        await vm.pingGateway()
        let secondTimer = try #require(vm.gatewayResultClearing)
        await waitUntil { started.value == 2 }
        #expect(started.value == 2)

        lifetimes[0].continuation.finish()
        await firstTimer.value
        #expect(vm.lastGatewayResult == "192.168.1.1 • 12 ms")
        #expect(vm.lastGatewayOutcome == .answered)

        lifetimes[1].continuation.finish()
        await secondTimer.value
        #expect(vm.lastGatewayResult == nil)
    }

    @Test func pingGatewayCallsDetectGateway() async {
        let gatewayService = MockGatewayService()
        let vm = makeVM(gatewayService: gatewayService)
        await vm.pingGateway()
        #expect(gatewayService.detectCallCount == 1)
    }
}
