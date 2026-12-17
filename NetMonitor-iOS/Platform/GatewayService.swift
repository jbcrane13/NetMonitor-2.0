import Foundation
import NetMonitorCore
import Network
import NetworkScanKit

@MainActor
@Observable
final class GatewayService: GatewayServiceProtocol {
    private(set) var lastError: String?

    /// A finished detection, with what says which network it was made on and which request
    /// made it. Map, Tools and the dashboard each show what their own service holds (#722).
    private struct Finished {
        let detection: GatewayDetection
        /// The join it was measured under, start to finish.
        let join: JoinToken
        /// The phone's addresses and the routed gateway when it started (`network(addresses:routedGateway:)`);
        /// nil when either could not be read.
        let network: String?
        let request: Int
    }

    private var finished: Finished?
    private var history: [Double] = []
    private var requestsStarted = 0
    private var requestsRunning = 0
    private let joinClock: NetworkJoinClock
    /// Set once the stored result has been read on what is not provably its network: it does
    /// not come back, whatever the network reads later.
    @ObservationIgnored private var hasLeftItsNetwork = false

    private let pingService: any PingServiceProtocol
    /// The default gateway the routing table names, read once for each detection; nil when it
    /// names none the app can be sure of, which is not evidence that there is none.
    private let routedGateway: @Sendable () -> String?
    /// The subnet's first host, used only when the table named no gateway.
    private let subnetGuess: @Sendable () -> String?
    /// The phone's own addresses, nil when they cannot be read.
    private let addresses: @Sendable () -> String?
    private static let maxHistory = 60

    /// The phone's IPv4 address and subnet on Wi-Fi (`en0`), as text; nil off Wi-Fi, which
    /// includes an iPad on a wired adapter.
    nonisolated static func localAddresses() -> String? {
        NetworkUtilities.detectLocalIPv4Network().map { "\($0.interfaceAddress)/\($0.netmask)" }
    }

    /// What the app can read of which network the phone is on: its addresses and the gateway
    /// the routing table names. nil when either cannot be read, and then nothing proves a
    /// network is the same one. Two networks alike in all three still read the same.
    nonisolated static func network(addresses: String?, routedGateway: String?) -> String? {
        guard let addresses, let routedGateway else { return nil }
        return "\(addresses) via \(routedGateway)"
    }

    /// `network(addresses:routedGateway:)` as the system reads now.
    nonisolated static func networkNow() -> String? {
        network(addresses: localAddresses(), routedGateway: NetworkUtilities.detectRoutedGateway())
    }

    init(
        pingService: any PingServiceProtocol = PingService(),
        routedGateway: @escaping @Sendable () -> String? = { NetworkUtilities.detectRoutedGateway() },
        subnetGuess: @escaping @Sendable () -> String? = { NetworkUtilities.guessGatewayFromSubnet() },
        addresses: @escaping @Sendable () -> String? = { GatewayService.localAddresses() },
        joinClock: NetworkJoinClock = .shared
    ) {
        self.pingService = pingService
        self.routedGateway = routedGateway
        self.subnetGuess = subnetGuess
        self.addresses = addresses
        self.joinClock = joinClock
    }

    var isLoading: Bool {
        requestsRunning > 0
    }

    /// What the last finished detection established; nil until one finishes on this network.
    var detection: GatewayDetection? {
        current?.detection
    }

    /// The routed gateway's recent latencies on this network (newest first, max 60), for the
    /// dashboard's jitter and stability chart. A guessed host's replies are not among them.
    var latencyHistory: [Double] {
        current == nil ? [] : history
    }

    /// The stored result while it is this network's, checked afresh on every read (#722):
    /// - when the phone's addresses and the routed gateway can be read, both now and when the
    ///   detection started, they decide: the same, it stands; different, it ends, whatever
    ///   the join clock says (a join can be reported before the interface and route settle);
    /// - when either cannot be read, only the join vouches for it: it stands under the join
    ///   it was measured under (unreadable is not proof of a move) and not after another
    ///   (nor proof of none; every resume counts as a join).
    /// Once it ends it is gone, whatever the network reads later.
    private var current: Finished? {
        guard let finished, !hasLeftItsNetwork else { return nil }
        let stands = switch reading(of: finished.network) {
        case .same: true
        case .different: false
        case .unknown: finished.join == joinClock.token(for: nil)
        }
        guard stands else {
            hasLeftItsNetwork = true
            return nil
        }
        return finished
    }

    private enum NetworkReading {
        case same, different, unknown
    }

    /// How the network reads now against `network`, as read earlier.
    private func reading(of network: String?) -> NetworkReading {
        guard let network, let now = Self.network(addresses: addresses(), routedGateway: routedGateway()) else { return .unknown }
        return network == now ? .same : .different
    }

    var gateway: GatewayInfo? {
        switch detection {
        case let .routed(gateway): gateway
        case let .unavailable(guess): guess
        case nil: nil
        }
    }

    @discardableResult
    func detectGateway() async -> GatewayDetection? {
        requestsRunning += 1
        defer { requestsRunning -= 1 }
        lastError = nil
        requestsStarted += 1
        let request = requestsStarted
        let join = joinClock.token(for: nil)
        let routed = routedGateway()
        let network = Self.network(addresses: addresses(), routedGateway: routed)
        guard let address = routed ?? subnetGuess() else {
            lastError = "Could not detect gateway"
            record(Finished(detection: .unavailable(guess: nil), join: join, network: network, request: request))
            return .unavailable(guess: nil)
        }

        let latency = await measureLatency(to: address)

        // A probe cut short has measured nothing. Nothing is cleared here: what is stored is
        // given out only while it is this network's.
        guard !Task.isCancelled else { return nil }
        // A join while the probe was out: the phone may have been on another network for part
        // of it, even if it reads the same now (A, then B, then A again). Only the join count
        // says so. And under one join, a network that reads differently from when the probe
        // started is another network. Either way this call established nothing.
        guard join == joinClock.token(for: nil), reading(of: network) != .different else { return nil }

        let measured = GatewayInfo(ipAddress: address, macAddress: nil, vendor: nil, latency: latency)
        let detection: GatewayDetection = routed == nil ? .unavailable(guess: measured) : .routed(measured)
        record(Finished(detection: detection, join: join, network: network, request: request))
        return detection
    }

    /// Stores a finished detection unless one that started later already has: of two that
    /// overlap, the later start is the newer measurement, whichever finishes last.
    private func record(_ result: Finished) {
        if let finished, finished.request > result.request {
            return
        }
        if current == nil {
            history = []
        }
        if let latency = result.detection.routedGateway?.latency {
            history = Array(([latency] + history).prefix(Self.maxHistory))
        }
        finished = result
        hasLeftItsNetwork = false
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
