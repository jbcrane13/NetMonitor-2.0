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
        /// What could be read of the network when the detection started.
        let network: NetworkEvidence
        let request: Int
    }

    private var finished: Finished?
    private var history: [Double] = []
    /// Where and under which join the history was measured, kept apart from the last result.
    private var historyEvidence = NetworkEvidence.unreadable
    private var historyJoin: JoinToken?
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

    /// What the system reads now of which network the phone is on.
    nonisolated static func evidenceNow() -> NetworkEvidence {
        NetworkEvidence(addresses: localAddresses(), routedGateway: NetworkUtilities.detectRoutedGateway())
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
    /// The history has its own record of where it was measured: a later look that could read
    /// nothing must not carry it onto another network.
    var latencyHistory: [Double] {
        guard current != nil, continues(from: historyEvidence, under: historyJoin, to: evidenceNow(), under: joinClock.token(for: nil)) else {
            return []
        }
        return history
    }

    /// The stored result while it is this network's, checked afresh on every read (#722).
    /// What can be read of the network, now and when the detection started, is compared part
    /// by part (`NetworkEvidence`):
    /// - a part that differs ends the result, whatever the join clock says (a join can be
    ///   reported before the interface and route settle);
    /// - every part readable and equal, it stands, also after a join (a resume on the same
    ///   network);
    /// - otherwise nothing is proved, and only the join vouches: it stands under the join it
    ///   was measured under and not after another (every resume counts as a join).
    /// Once it ends it is gone, whatever the network reads later.
    private var current: Finished? {
        guard let finished, !hasLeftItsNetwork else { return nil }
        guard continues(from: finished.network, under: finished.join, to: evidenceNow(), under: joinClock.token(for: nil)) else {
            hasLeftItsNetwork = true
            return nil
        }
        return finished
    }

    private func evidenceNow() -> NetworkEvidence {
        NetworkEvidence(addresses: addresses(), routedGateway: routedGateway())
    }

    /// Whether something measured on `evidence` under `join` is still about the network that
    /// reads as `later` under `laterJoin`.
    private func continues(from evidence: NetworkEvidence, under join: JoinToken?, to later: NetworkEvidence, under laterJoin: JoinToken) -> Bool {
        switch evidence.compared(to: later) {
        case .same: true
        case .different: false
        case .unknown: join == laterJoin
        }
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
        let network = NetworkEvidence(addresses: addresses(), routedGateway: routed)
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
        guard join == joinClock.token(for: nil), network.compared(to: evidenceNow()) != .different else { return nil }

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
        // The history goes on only where the last result still stands and the history's own
        // network is this result's: an unreadable look in between proves nothing about it.
        if current == nil || !continues(from: historyEvidence, under: historyJoin, to: result.network, under: result.join) {
            history = []
            historyEvidence = .unreadable
        }
        historyEvidence = result.network.filled(from: historyEvidence)
        historyJoin = result.join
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
