import Foundation
import NetMonitorCore
import Network
import NetworkScanKit

@MainActor
@Observable
final class GatewayService: GatewayServiceProtocol {
    private(set) var gateway: GatewayInfo?
    private(set) var isLoading: Bool = false
    private(set) var lastError: String?

    /// Rolling history of recent latency measurements (newest first, max 60).
    /// Used by the dashboard jitter/stability visualization.
    private(set) var latencyHistory: [Double] = []

    private let pingService: any PingServiceProtocol
    /// One read of the routing table for each detection.
    private let routeLookup: @Sendable () -> NetworkUtilities.DefaultRouteLookup
    /// The subnet's first host, used only when the table could not be read.
    private let subnetGuess: @Sendable () -> String?
    private static let maxHistory = 60

    init(
        pingService: any PingServiceProtocol = PingService(),
        routeLookup: @escaping @Sendable () -> NetworkUtilities.DefaultRouteLookup = { NetworkUtilities.lookUpDefaultRoute() },
        subnetGuess: @escaping @Sendable () -> String? = { NetworkUtilities.guessGatewayFromSubnet() }
    ) {
        self.pingService = pingService
        self.routeLookup = routeLookup
        self.subnetGuess = subnetGuess
    }

    func detectGateway() async {
        isLoading = true
        lastError = nil

        defer { isLoading = false }

        // A routed gateway is the gateway even if it ignores pings. A table with no default
        // route has none, whatever answers nearby. A table that could not be read leaves only
        // a guess, marked as one: answering does not make it a router.
        let gatewayIP: String
        let isGuessed: Bool
        switch routeLookup() {
        case let .gateway(address):
            (gatewayIP, isGuessed) = (address, false)
        case .noDefaultRoute:
            lastError = "Could not detect gateway"
            gateway = nil
            return
        case .unavailable:
            guard let guess = subnetGuess() else {
                lastError = "Could not detect gateway"
                gateway = nil
                return
            }
            (gatewayIP, isGuessed) = (guess, true)
        }

        let latency = await measureLatency(to: gatewayIP)

        // A probe cut short has measured nothing: the last measurement stands.
        guard !Task.isCancelled else { return }

        if let latency {
            latencyHistory.insert(latency, at: 0)
            if latencyHistory.count > Self.maxHistory {
                latencyHistory = Array(latencyHistory.prefix(Self.maxHistory))
            }
        }

        gateway = GatewayInfo(
            ipAddress: gatewayIP,
            macAddress: nil,
            vendor: nil,
            latency: latency,
            isGuessed: isGuessed
        )
    }

    /// Measure gateway latency via ICMP ping (3 probes, best of 3).
    private func measureLatency(to host: String) async -> Double? {
        let stream = await pingService.ping(host: host, count: 3, timeout: 2)

        var best: Double?
        for await result in stream where !result.isTimeout {
            if let current = best {
                best = min(current, result.time)
            } else {
                best = result.time
            }
        }
        return best
    }
}
