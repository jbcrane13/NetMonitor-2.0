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
    /// The last gateway ping reached an address the routing table gave.
    private(set) var isGatewayConfirmed = false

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
        currentNetwork: @escaping @MainActor () -> NetworkProfile? = { CurrentNetwork.detected() }
    ) {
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
        if deviceDiscoveryService.lastScanLackedNetwork {
            addActivity(tool: "Network Scan", target: "Local Network", result: "No local network", success: false)
            return
        }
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
        await gatewayService.detectGateway()

        if let gateway = gatewayService.gateway {
            // #783: a timeout and a guessed address are said, not reported as a connection.
            let address = gateway.isAssumed ? "\(gateway.ipAddress) (guessed)" : gateway.ipAddress
            let outcome = gateway.latencyText ?? "No reply"
            lastGatewayResult = "\(address) • \(outcome)"
            isGatewayConfirmed = gateway.latency != nil && !gateway.isAssumed

            addActivity(
                tool: "Ping",
                target: gateway.ipAddress,
                result: gateway.isAssumed ? "\(outcome) (guessed gateway)" : outcome,
                success: gateway.latency != nil
            )

            // Clear result after 5 seconds
            Task {
                try? await Task.sleep(for: .seconds(5))
                lastGatewayResult = nil
            }
        } else {
            lastGatewayResult = "No gateway found"
            isGatewayConfirmed = false

            // Clear result after 5 seconds
            Task {
                try? await Task.sleep(for: .seconds(5))
                lastGatewayResult = nil
            }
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
