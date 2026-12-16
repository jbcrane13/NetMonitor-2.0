import Foundation
import NetMonitorCore
import Network
import NetworkScanKit

@MainActor
@Observable
final class GatewayService: GatewayServiceProtocol {
    private(set) var detection: GatewayDetection?
    private(set) var isLoading: Bool = false
    private(set) var lastError: String?

    /// Rolling history of recent latency measurements (newest first, max 60).
    /// Used by the dashboard jitter/stability visualization.
    private(set) var latencyHistory: [Double] = []

    private let pingService: any PingServiceProtocol
    /// The default gateway the routing table names, read once for each detection; nil when it
    /// names none the app can be sure of, which is not evidence that there is none.
    private let routedGateway: @Sendable () -> String?
    /// The subnet's first host, used only when the table named no gateway.
    private let subnetGuess: @Sendable () -> String?
    private static let maxHistory = 60

    init(
        pingService: any PingServiceProtocol = PingService(),
        routedGateway: @escaping @Sendable () -> String? = { NetworkUtilities.detectRoutedGateway() },
        subnetGuess: @escaping @Sendable () -> String? = { NetworkUtilities.guessGatewayFromSubnet() },
        joinClock: NetworkJoinClock = .shared
    ) {
        self.pingService = pingService
        self.routedGateway = routedGateway
        self.subnetGuess = subnetGuess
    }

    var gateway: GatewayInfo? {
        switch detection {
        case let .routed(gateway): gateway
        case let .unavailable(guess): guess
        case nil: nil
        }
    }

    func detectGateway() async {
        isLoading = true
        lastError = nil

        defer { isLoading = false }

        let routed = routedGateway()
        guard let address = routed ?? subnetGuess() else {
            lastError = "Could not detect gateway"
            detection = .unavailable(guess: nil)
            return
        }

        let latency = await measureLatency(to: address)

        // A probe cut short has measured nothing: the last measurement stands.
        guard !Task.isCancelled else { return }

        if let latency {
            latencyHistory.insert(latency, at: 0)
            if latencyHistory.count > Self.maxHistory {
                latencyHistory = Array(latencyHistory.prefix(Self.maxHistory))
            }
        }

        let measured = GatewayInfo(ipAddress: address, macAddress: nil, vendor: nil, latency: latency)
        detection = routed == nil ? .unavailable(guess: measured) : .routed(measured)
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
