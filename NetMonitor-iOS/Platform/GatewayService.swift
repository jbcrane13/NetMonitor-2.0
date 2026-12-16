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
    /// The default gateway from the routing table; nil when there is no default route.
    private let routedGatewayProvider: @Sendable () -> String?
    /// The fallback when there is no route: a guess from the subnet.
    private let guessedGatewayProvider: @Sendable () -> String?
    private static let maxHistory = 60

    init(
        pingService: any PingServiceProtocol = PingService(),
        routedGatewayProvider: @escaping @Sendable () -> String? = { NetworkUtilities.detectRoutedGateway() },
        guessedGatewayProvider: @escaping @Sendable () -> String? = { NetworkUtilities.detectDefaultGateway() }
    ) {
        self.pingService = pingService
        self.routedGatewayProvider = routedGatewayProvider
        self.guessedGatewayProvider = guessedGatewayProvider
    }

    func detectGateway() async {
        isLoading = true
        lastError = nil

        defer { isLoading = false }

        let routedGateway = routedGatewayProvider()
        guard let gatewayIP = routedGateway ?? guessedGatewayProvider() else {
            lastError = "Could not detect gateway"
            gateway = nil
            return
        }

        let latency = await measureLatency(to: gatewayIP)

        // A probe cut short has measured nothing: the last measurement stands.
        guard !Task.isCancelled else { return }

        // Without a default route the address is only the subnet's first host, so it counts as
        // the gateway only if something answers there. A routed gateway may just ignore pings.
        guard routedGateway != nil || latency != nil else {
            lastError = "Could not detect gateway"
            gateway = nil
            return
        }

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
            latency: latency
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
