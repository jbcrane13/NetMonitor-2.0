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
        let join: JoinToken
        /// nil when they could not be read, as off Wi-Fi.
        let addresses: String?
        let request: Int
    }

    private var finished: Finished?
    private var history: [Double] = []
    private var requestsStarted = 0
    private var requestsRunning = 0
    private let joinClock: NetworkJoinClock
    /// The phone's addresses as read once for a join, so reading a result does not reread them.
    @ObservationIgnored private var addressesRead: (join: JoinToken, addresses: String?)?

    private let pingService: any PingServiceProtocol
    /// The default gateway the routing table names, read once for each detection; nil when it
    /// names none the app can be sure of, which is not evidence that there is none.
    private let routedGateway: @Sendable () -> String?
    /// The subnet's first host, used only when the table named no gateway.
    private let subnetGuess: @Sendable () -> String?
    /// What the app can read of which network the phone is on.
    private let networkIdentity: @Sendable () -> String?
    private static let maxHistory = 60

    /// The phone's IPv4 address and subnet on Wi-Fi, as text: what the app can read of which
    /// network it is on. Two networks with the same addressing read the same.
    nonisolated static func localAddresses() -> String? {
        NetworkUtilities.detectLocalIPv4Network().map { "\($0.interfaceAddress)/\($0.netmask)" }
    }

    init(
        pingService: any PingServiceProtocol = PingService(),
        routedGateway: @escaping @Sendable () -> String? = { NetworkUtilities.detectRoutedGateway() },
        subnetGuess: @escaping @Sendable () -> String? = { NetworkUtilities.guessGatewayFromSubnet() },
        networkIdentity: @escaping @Sendable () -> String? = { GatewayService.localAddresses() },
        joinClock: NetworkJoinClock = .shared
    ) {
        self.pingService = pingService
        self.routedGateway = routedGateway
        self.subnetGuess = subnetGuess
        self.networkIdentity = networkIdentity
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

    /// The stored result while it is this network's: made under the current join, or, since
    /// the join clock also moves on a resume and on a path update that changes nothing, with
    /// the phone's addresses as they are now. Checked whenever it is read, so no consumer
    /// takes another network's gateway for this one's, and none loses it on a resume.
    private var current: Finished? {
        guard let finished else { return nil }
        return isThisNetwork(join: finished.join, addresses: finished.addresses) ? finished : nil
    }

    /// Whether something measured under `join`, with the phone's addresses as given, was
    /// measured on the network the phone is on now. Addresses that could not be read say
    /// nothing: after a join they do not make it the same network.
    private func isThisNetwork(join: JoinToken, addresses: String?) -> Bool {
        let now = joinClock.token(for: nil)
        if join == now {
            return true
        }
        guard let addresses else { return false }
        return addresses == self.addresses(under: now)
    }

    private func addresses(under join: JoinToken) -> String? {
        if let addressesRead, addressesRead.join == join {
            return addressesRead.addresses
        }
        let addresses = networkIdentity()
        addressesRead = (join, addresses)
        return addresses
    }

    var gateway: GatewayInfo? {
        switch detection {
        case let .routed(gateway): gateway
        case let .unavailable(guess): guess
        case nil: nil
        }
    }

    func detectGateway() async {
        requestsRunning += 1
        defer { requestsRunning -= 1 }
        lastError = nil
        requestsStarted += 1
        let request = requestsStarted
        let join = joinClock.token(for: nil)
        let addresses = addresses(under: join)

        let routed = routedGateway()
        guard let address = routed ?? subnetGuess() else {
            lastError = "Could not detect gateway"
            record(Finished(detection: .unavailable(guess: nil), join: join, addresses: addresses, request: request))
            return
        }

        let latency = await measureLatency(to: address)

        // A probe cut short has measured nothing. Nothing is cleared here: what is stored is
        // given out only while it is this network's.
        guard !Task.isCancelled else { return }
        // The phone changed network meanwhile: this is the old network's measurement.
        guard isThisNetwork(join: join, addresses: addresses) else { return }

        let measured = GatewayInfo(ipAddress: address, macAddress: nil, vendor: nil, latency: latency)
        let detection: GatewayDetection = routed == nil ? .unavailable(guess: measured) : .routed(measured)
        record(Finished(detection: detection, join: joinClock.token(for: nil), addresses: addresses, request: request))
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
