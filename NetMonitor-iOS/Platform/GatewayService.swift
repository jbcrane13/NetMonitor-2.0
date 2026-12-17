import Foundation
import NetMonitorCore
import Network
import NetworkScanKit

@MainActor
@Observable
final class GatewayService: GatewayServiceProtocol {
    private(set) var isLoading: Bool = false
    private(set) var lastError: String?

    /// The routed gateway's recent latencies (newest first, max 60), for the dashboard's jitter
    /// and stability chart. A guessed host's replies are not among them.
    private(set) var latencyHistory: [Double] = []

    /// The last finished detection and the join it started under. Map, Tools and the dashboard
    /// each show what their service holds, so a detection on another network that is cut short
    /// drops it: the old network's gateway is not left standing as this one's (#722).
    private var finished: (detection: GatewayDetection, join: JoinToken)?
    private let joinClock: NetworkJoinClock

    private let pingService: any PingServiceProtocol
    /// The default gateway the routing table names, read once for each detection; nil when it
    /// names none the app can be sure of, which is not evidence that there is none.
    private let routedGateway: @Sendable () -> String?
    /// The subnet's first host, used only when the table named no gateway.
    private let subnetGuess: @Sendable () -> String?
    private static let maxHistory = 60

    /// The phone's IPv4 address and subnet on Wi-Fi, as text: what the app can read of which
    /// network it is on. Two networks with the same addressing read the same.
    nonisolated static func localAddresses() -> String {
        NetworkUtilities.detectLocalIPv4Network().map { "\($0.interfaceAddress)/\($0.netmask)" } ?? "none"
    }

    init(
        pingService: any PingServiceProtocol = PingService(),
        routedGateway: @escaping @Sendable () -> String? = { NetworkUtilities.detectRoutedGateway() },
        subnetGuess: @escaping @Sendable () -> String? = { NetworkUtilities.guessGatewayFromSubnet() },
        networkIdentity: @escaping @Sendable () -> String = { GatewayService.localAddresses() },
        joinClock: NetworkJoinClock = .shared
    ) {
        self.pingService = pingService
        self.routedGateway = routedGateway
        self.subnetGuess = subnetGuess
        self.joinClock = joinClock
    }

    /// What the last finished detection established; nil until one finishes.
    var detection: GatewayDetection? {
        finished?.detection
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

        let join = joinClock.token(for: nil)
        let routed = routedGateway()
        guard let address = routed ?? subnetGuess() else {
            lastError = "Could not detect gateway"
            record(.unavailable(guess: nil), under: join)
            return
        }

        let latency = await measureLatency(to: address)

        // A probe cut short has measured nothing, and one the phone changed network during
        // measured the old network. The last measurement stands only if it is this network's.
        guard !Task.isCancelled, joinClock.isCurrent(join) else {
            if finished?.join != join || !joinClock.isCurrent(join) {
                finished = nil
            }
            return
        }

        let measured = GatewayInfo(ipAddress: address, macAddress: nil, vendor: nil, latency: latency)
        record(routed == nil ? .unavailable(guess: measured) : .routed(measured), under: join)
    }

    private func record(_ detection: GatewayDetection, under join: JoinToken) {
        if let latency = detection.routedGateway?.latency {
            latencyHistory = Array(([latency] + latencyHistory).prefix(Self.maxHistory))
        }
        finished = (detection, join)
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
