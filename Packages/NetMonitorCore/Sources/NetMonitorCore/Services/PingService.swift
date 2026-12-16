import Foundation
import Network
import NetworkScanKit

public actor PingService: PingServiceProtocol {

    // MARK: - State

    /// IDs of ping runs currently in flight on this actor instance.
    /// A set (not a single ID) because callers may invoke `ping()` multiple times
    /// concurrently on the same `PingService` instance (e.g. pinging several anchor
    /// hosts at once) — each run must track its own liveness independently rather
    /// than the most-recently-started run silently invalidating the others.
    private var activeRunIDs: Set<UUID> = []

    /// Dedicated queue isolates TCP ping measurements from other traffic.
    ///
    /// SAFETY: nonisolated is safe here because DispatchQueue is an immutable, thread-safe
    /// reference created at init and never reassigned (let). Accessing it from outside the
    /// actor's isolation domain is safe — DispatchQueue itself is Sendable.
    nonisolated private let pingQueue = DispatchQueue(label: "com.netmonitor.ping", qos: .userInteractive)

    public init() {}

    // MARK: - Public API

    public func ping(
        host: String,
        count: Int = 4,
        timeout: TimeInterval = 5
    ) -> AsyncStream<PingResult> {
        // Registered before the stream exists, and ended by the stream's own termination: a
        // consumer cancelled at any point ends exactly this run, even before it started (#451).
        let runID = beginRun()
        return AsyncStream { continuation in
            continuation.onTermination = { _ in
                Task { await self.endRun(runID: runID) }
            }
            Task {
                let resolvedIP = await resolveHost(host)

                // Try ICMP first; fall back to TCP if socket creation fails
                if let socket = try? ICMPSocket() {
                    await self.pingICMP(
                        socket: socket,
                        target: (host, resolvedIP),
                        count: count,
                        timeout: timeout,
                        runID: runID,
                        continuation: continuation
                    )
                } else {
                    await self.pingTCP(
                        host: host,
                        ip: resolvedIP,
                        count: count,
                        timeout: timeout,
                        runID: runID,
                        continuation: continuation
                    )
                }

                self.endRun(runID: runID)
                continuation.finish()
            }
        }
    }

    /// Whether a run is in progress, for tests.
    var hasActiveRun: Bool { !activeRunIDs.isEmpty }

    public func stop() async {
        activeRunIDs.removeAll()
    }

    public func calculateStatistics(_ results: [PingResult], requestedCount: Int? = nil) async -> PingStatistics? {
        guard !results.isEmpty else { return nil }

        let transmitted = requestedCount ?? results.count
        let successfulResults = results.filter { !$0.isTimeout }
        let received = successfulResults.count

        let packetLoss = transmitted > 0
            ? Double(transmitted - received) / Double(transmitted) * 100.0
            : 0.0

        let times = successfulResults.map(\.time)
        let minTime = times.min() ?? 0
        let maxTime = times.max() ?? 0
        let avgTime = times.isEmpty ? 0 : times.reduce(0, +) / Double(times.count)

        let variance = times.isEmpty ? 0 : times.map { pow($0 - avgTime, 2) }.reduce(0, +) / Double(times.count)
        let stdDev = sqrt(variance)

        return PingStatistics(
            host: results.first?.host ?? "",
            transmitted: transmitted,
            received: received,
            packetLoss: packetLoss,
            minTime: minTime,
            maxTime: maxTime,
            avgTime: avgTime,
            stdDev: stdDev
        )
    }

    // MARK: - Run Management

    private func beginRun() -> UUID {
        let runID = UUID()
        activeRunIDs.insert(runID)
        return runID
    }

    private func shouldContinue(runID: UUID) -> Bool {
        activeRunIDs.contains(runID)
    }

    private func endRun(runID: UUID) {
        activeRunIDs.remove(runID)
    }

    // MARK: - DNS Resolution

    private func resolveHost(_ host: String) async -> String? {
        await ServiceUtilities.resolveHostname(host)
    }

    // MARK: - ICMP Ping (primary path)

    /// - Parameter target: the host as given and its resolved address, if any.
    private func pingICMP(
        socket: ICMPSocket,
        target: (host: String, ip: String?),
        count: Int,
        timeout: TimeInterval,
        runID: UUID,
        continuation: AsyncStream<PingResult>.Continuation
    ) async {
        let (host, ip) = target
        let targetIP = ip ?? host

        for seq in 1...count {
            guard shouldContinue(runID: runID) else { break }

            let response = await socket.sendPing(to: targetIP, timeout: timeout)

            continuation.yield(Self.pingResult(sequence: seq, host: host, ip: ip, response: response))

            if seq < count {
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// One Ping row for an ICMP probe's response: an echo reply is a success, anything else a timeout.
    /// The row's TTL is the one the reply arrived with (#724); a row with no reply has none.
    static func pingResult(sequence: Int, host: String, ip: String?, response: ICMPResponse) -> PingResult {
        let isTimeout: Bool
        let ttl: Int?
        switch response.kind {
        case .echoReply:
            isTimeout = false
            ttl = response.ttl
        case .timeout, .timeExceeded, .error:
            isTimeout = true
            ttl = nil
        }

        return PingResult(
            sequence: sequence,
            host: host,
            ipAddress: ip,
            ttl: ttl,
            time: response.rtt,
            size: 64,
            isTimeout: isTimeout,
            method: .icmp
        )
    }

    // MARK: - TCP Ping (fallback when ICMP socket creation fails)

    private func pingTCP(
        host: String,
        ip: String?,
        count: Int,
        timeout: TimeInterval,
        runID: UUID,
        continuation: AsyncStream<PingResult>.Continuation
    ) async {
        for seq in 1...count {
            guard shouldContinue(runID: runID) else { break }

            let (success, connectTime) = await self.connectTest(
                host: ip ?? host,
                timeout: timeout
            )
            let elapsed = connectTime * 1000

            let result = PingResult(
                sequence: seq,
                host: host,
                ipAddress: ip,
                // A TCP connect has no reply packet to read a TTL from.
                ttl: nil,
                time: elapsed,
                size: 64,
                isTimeout: !success,
                method: .tcp
            )
            continuation.yield(result)

            if seq < count {
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Try connecting to multiple common ports concurrently — succeed if ANY responds.
    /// Measures only the TCP handshake: timestamps captured synchronously on pingQueue,
    /// before any Task spawn or actor hop.
    private func connectTest(host: String, timeout: TimeInterval) async -> (success: Bool, elapsed: TimeInterval) {
        let ports: [NWEndpoint.Port] = [.https, .http, 22]
        let hostEndpoint = NWEndpoint.Host(host)

        let queue = pingQueue
        return await withTaskGroup(of: (Bool, TimeInterval).self, returning: (Bool, TimeInterval).self) { group in
            for port in ports {
                group.addTask {
                    let result = await withConnectionSlot { () async -> (Bool, TimeInterval) in
                        let connection = NWConnection(to: .hostPort(host: hostEndpoint, port: port), using: .tcp)
                        let start = Date()

                        return await withNWConnection(
                            connection,
                            on: queue,
                            timeout: .seconds(timeout),
                            timeoutValue: (false, timeout)
                        ) { state in
                            // Capture elapsed SYNCHRONOUSLY on pingQueue — true handshake time.
                            let elapsed = Date().timeIntervalSince(start)
                            switch state {
                            case .ready:
                                return .complete((true, elapsed))
                            case .failed(let error):
                                // A refused TCP handshake still proves the host is reachable.
                                if case NWError.posix(let code) = error, code == .ECONNREFUSED {
                                    return .complete((true, elapsed))
                                }
                                return .complete((false, elapsed))
                            case .cancelled:
                                return .complete((false, elapsed))
                            default:
                                return nil
                            }
                        }
                    }

                    return result ?? (false, timeout)
                }
            }

            // Return true as soon as any port succeeds, with its elapsed time
            var bestElapsed: TimeInterval = 0
            for await (success, elapsed) in group {
                if success {
                    group.cancelAll()
                    return (true, elapsed)
                }
                bestElapsed = max(bestElapsed, elapsed)
            }
            return (false, bestElapsed)
        }
    }
}
