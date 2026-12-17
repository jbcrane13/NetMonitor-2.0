import Foundation
import NetMonitorCore
import SwiftData

@MainActor
@Observable
final class ToolsViewModel {
    var recentResults: [ToolActivityItem] { activityLog.entries }
    private(set) var isPingRunning = false
    private(set) var isPortScanRunning = false
    private(set) var currentPingResults: [PingResult] = []
    private(set) var currentPortScanResults: [PortScanResult] = []
    private(set) var lastGatewayResult: String?
    /// What the last Ping Gateway found, for the colour of its result line.
    private(set) var lastGatewayOutcome: GatewayPingOutcome?
    private var gatewayPings = 0
    /// Removes the Ping Gateway result line once it has been up for `gatewayResultLifetime`.
    private(set) var gatewayResultClearing: Task<Void, Never>?
    private let gatewayResultLifetime: @Sendable () async -> Void

    /// The network a scan started here is about (#582).
    private let currentNetwork: @MainActor () -> NetworkProfile?
    let pingService: any PingServiceProtocol
    let portScannerService: any PortScannerServiceProtocol
    let dnsLookupService: any DNSLookupServiceProtocol
    let wakeOnLANService: any WakeOnLANServiceProtocol
    let deviceDiscoveryService: any DeviceDiscoveryServiceProtocol
    let gatewayService: any GatewayServiceProtocol
    private let activityLog: ToolActivityLog
    private let reviewPrompt: ReviewPromptPolicy?

    init(
        pingService: any PingServiceProtocol = PingService(),
        portScannerService: any PortScannerServiceProtocol = PortScannerService(),
        dnsLookupService: any DNSLookupServiceProtocol = DNSLookupService(),
        wakeOnLANService: any WakeOnLANServiceProtocol = WakeOnLANService(),
        deviceDiscoveryService: any DeviceDiscoveryServiceProtocol = DeviceDiscoveryService.shared,
        gatewayService: any GatewayServiceProtocol = GatewayService(),
        activityLog: ToolActivityLog = .shared,
        reviewPrompt: ReviewPromptPolicy? = nil,
        gatewayResultLifetime: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(5)) },
        currentNetwork: @escaping @MainActor () -> NetworkProfile? = { CurrentNetwork.detected() }
    ) {
        self.gatewayResultLifetime = gatewayResultLifetime
        self.currentNetwork = currentNetwork
        self.pingService = pingService
        self.portScannerService = portScannerService
        self.dnsLookupService = dnsLookupService
        self.wakeOnLANService = wakeOnLANService
        self.deviceDiscoveryService = deviceDiscoveryService
        self.gatewayService = gatewayService
        self.activityLog = activityLog
        self.reviewPrompt = reviewPrompt
    }

    var isScanning: Bool {
        deviceDiscoveryService.isScanning
    }

    func runPing(host: String, count: Int = 4) async {
        guard !isPingRunning else { return }
        isPingRunning = true
        currentPingResults = []

        defer { isPingRunning = false }

        let stream = await pingService.ping(host: host, count: count, timeout: 5)

        for await result in stream {
            currentPingResults.append(result)
        }

        if let stats = await pingService.calculateStatistics(currentPingResults, requestedCount: nil) {
            addActivity(
                tool: "Ping",
                target: host,
                result: "\(String(format: "%.0f", stats.avgTime)) ms avg",
                success: stats.received > 0
            )
        }
    }

    func stopPing() async {
        await pingService.stop()
    }

    func runPortScan(host: String, ports: [Int]) async {
        guard !isPortScanRunning else { return }
        isPortScanRunning = true
        currentPortScanResults = []

        defer { isPortScanRunning = false }

        let stream = await portScannerService.scan(host: host, ports: ports, timeout: 2)

        for await result in stream where result.state == .open {
            currentPortScanResults.append(result)
        }

        let openCount = currentPortScanResults.count
        addActivity(
            tool: "Port Scan",
            target: host,
            result: "\(openCount) ports open",
            success: true
        )
    }

    func stopPortScan() async {
        await portScannerService.stop()
    }

    func runDNSLookup(domain: String) async -> DNSQueryResult? {
        let result = await dnsLookupService.lookup(domain: domain, recordType: .a, server: nil)

        if let result = result {
            addActivity(
                tool: "DNS Lookup",
                target: domain,
                result: "\(result.records.count) records",
                success: true
            )
        } else {
            addActivity(
                tool: "DNS Lookup",
                target: domain,
                result: "Failed",
                success: false
            )
        }

        return result
    }

    func sendWakeOnLAN(macAddress: String) async -> Bool {
        let success = await wakeOnLANService.wake(macAddress: macAddress, broadcastAddress: "255.255.255.255", port: 9)

        addActivity(
            tool: "Wake on LAN",
            target: macAddress,
            result: success ? "Sent" : "Failed",
            success: success
        )

        return success
    }

    func runNetworkScan() async {
        // The current network, so the devices are saved and listed under its ID (#582).
        let dropped = deviceDiscoveryService.droppedScanCount
        await deviceDiscoveryService.scanNetwork(profile: currentNetwork())
        // A scan dropped at publish or after it leaves no trace (#628).
        guard deviceDiscoveryService.droppedScanCount == dropped, deviceDiscoveryService.lastScanIsCurrent else { return }

        addActivity(
            tool: "Network Scan",
            target: "Local Network",
            result: "\(deviceDiscoveryService.discoveredDevices.count) devices",
            success: true
        )
        reviewPrompt?.recordScanCompleted()
    }

    func pingGateway() async {
        gatewayPings += 1
        let ping = gatewayPings
        // The line shows this tap's result or nothing: an earlier tap's result comes down now,
        // since its own timer no longer will.
        lastGatewayResult = nil
        lastGatewayOutcome = nil
        let found = await gatewayService.detectGateway()
        // Taps can overlap: only the latest reports, and only what its own detection found.
        guard ping == gatewayPings else { return }
        // Its probe was dropped (the network changed while it was out): it measured nothing,
        // and an earlier result the service still holds is not this tap's.
        guard let found else {
            lastGatewayResult = nil
            lastGatewayOutcome = nil
            return
        }

        // Only the gateway the routing table names is reported: a guessed host may not be the
        // router. One that did not answer was not reached (#722).
        if let gateway = found.routedGateway {
            let result = gateway.latencyText ?? "timeout"
            lastGatewayResult = "\(gateway.ipAddress) • \(result)"
            lastGatewayOutcome = gateway.latency == nil ? .timedOut : .answered

            addActivity(
                tool: "Ping",
                target: gateway.ipAddress,
                result: result,
                success: gateway.latency != nil
            )
        } else {
            lastGatewayResult = "Could not detect gateway"
            lastGatewayOutcome = .undetected
        }

        gatewayResultClearing = Task {
            await gatewayResultLifetime()
            // A later tap's result has its own timer.
            guard ping == gatewayPings else { return }
            lastGatewayResult = nil
        }
    }

    func clearActivity() {
        activityLog.clear()
    }

    private func addActivity(tool: String, target: String, result: String, success: Bool) {
        activityLog.add(tool: tool, target: target, result: result, success: success)
    }
}

// ToolActivityItem is defined in NetMonitorCore

/// What a Ping Gateway found.
enum GatewayPingOutcome: Equatable {
    /// The routed gateway answered.
    case answered
    /// The routed gateway did not answer.
    case timedOut
    /// The app could not name the gateway, so it reached nothing it can report.
    case undetected
}
