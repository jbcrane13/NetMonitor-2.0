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
    private let gatewayIPProvider: @Sendable () -> String?
    private let routedIPProvider: @Sendable () -> String?
    private static let maxHistory = 60

    init(
        pingService: any PingServiceProtocol = PingService(),
        gatewayIPProvider: @escaping @Sendable () -> String? = { NetworkUtilities.detectDefaultGateway() },
        routedIPProvider: @escaping @Sendable () -> String? = { NetworkUtilities.detectRoutedGateway() }
    ) {
        self.pingService = pingService
        self.gatewayIPProvider = gatewayIPProvider
        self.routedIPProvider = routedIPProvider
    }

    /// The router's address now, and whether it is a guess. Sends nothing.
    var address: (ip: String, isAssumed: Bool)? {
        gatewayIPProvider().map { ($0, routedIPProvider() != $0) }
    }

    func detectGateway() async {
        isLoading = true
        lastError = nil

        defer { isLoading = false }

        // Read before the probe: Wi-Fi or a VPN can change while it runs.
        guard let (gatewayIP, isAssumed) = address else {
            lastError = "Could not detect gateway"
            gateway = nil
            return
        }

        let latency = await measureLatency(to: gatewayIP)

        if let latency, !isAssumed {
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
            isAssumed: isAssumed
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

// MARK: - UI-test gateway

extension GatewayService {
    /// The gateway UI tests get, at an address nobody has (TEST-NET). Under `UITEST_FAKE_PING=1` it
    /// answers; under `UITEST_GATEWAY=silent|guessed` it never does, and is routed or guessed. Under `moves` it
    /// answers, at an address that follows the network-change counter (#1115). Under `drops` it answers, misses
    /// twice and answers again; under `guessed-answers` it is guessed and answers (#782);
    /// under `none` there is no address at all (#1148).
    static var uiTestFixture: GatewayService? {
        #if DEBUG
        let kind = ProcessInfo.processInfo.environment["UITEST_GATEWAY"]
        guard UITestBootstrap.isUITesting, kind != nil || UITestBootstrap.pingService != nil else { return nil }
        let changes = kind == "moves" ? NetworkJoinClock.shared.generation : JoinGeneration()
        let address: @Sendable () -> String = { "192.0.2.\(1 + changes.value)" }
        return GatewayService(
            pingService: UITestFakePingService(answers: kind != "silent" && kind != "guessed", silentPings: kind == "drops" ? [2, 3] : []),
            gatewayIPProvider: { kind == "none" ? nil : address() }, routedIPProvider: { kind?.hasPrefix("guessed") == true ? nil : address() }
        )
        #else
        return nil
        #endif
    }
}
