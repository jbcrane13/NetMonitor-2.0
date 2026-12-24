import Foundation
import Network
import Synchronization

/// Service for performing real ICMP traceroute using non-privileged BSD sockets.
///
/// Uses `SOCK_DGRAM/IPPROTO_ICMP` with incrementing TTL values. When a router
/// decrements TTL to zero, it returns an ICMP Time Exceeded message revealing
/// its IP address. When the destination is reached, it returns an Echo Reply.
///
/// Falls back to a single TCP probe if ICMP socket creation fails (e.g., in Simulator).
public actor TracerouteService: TracerouteServiceProtocol {

    // MARK: - Configuration

    public let defaultMaxHops: Int = 30
    public let defaultTimeout: TimeInterval = 2.0
    /// Number of probes sent per hop (standard traceroute uses 3).
    private let probesPerHop: Int = 3

    // MARK: - State

    /// Whether a trace is under way.
    public var isRunning: Bool { !producers.isEmpty }
    /// The task behind each trace under way. A trace is stopped by cancelling its own task,
    /// so a stopped trace can't be revived by the next one, and one trace ending doesn't
    /// end another (#751).
    private var producers: [Int: Task<Void, Never>] = [:]
    private var lastTraceID = 0

    // MARK: - Initialization

    private let checkHost: CheckHostTraceroute
    private let probe: Probe?
    private let linkStanding: Standing
    private let tcpProbeOverride: TCPProbe?
    private let nameOf: NameLookup
    private let resolve: Resolve
    private let generation: JoinGeneration
    private let localAtStart: LocalAtStart

    /// The IPv4 address a host name stands for.
    typealias Resolve = @Sendable (_ host: String) -> String?
    /// Reads this device's networks once, and answers whether an address may be on them.
    typealias LocalAtStart = @Sendable () -> @Sendable (_ ipv4: String) -> Bool
    /// One ICMP probe of a target with a TTL; nil when no ICMP socket opens.
    typealias Probe = @Sendable (_ targetIP: String, _ ttl: Int32, _ timeout: TimeInterval) async -> ICMPResponse?
    /// The name of a hop's address, when it has one.
    typealias NameLookup = @Sendable (_ ipAddress: String) async -> String?
    /// What this device knows about how near a target is.
    typealias Standing = @Sendable (_ targetIP: String) -> NetworkUtilities.LinkStanding
    /// One TCP probe of a target with a TTL.
    typealias TCPProbe = @Sendable (_ targetIP: String, _ ttl: Int32) -> TCPProbeResult

    public init() {
        checkHost = CheckHostTraceroute()
        probe = nil
        linkStanding = NetworkUtilities.LinkEvidence.standing
        tcpProbeOverride = nil
        nameOf = Self.reverseDNS
        resolve = ServiceUtilities.resolveHostnameSync
        generation = NetworkJoinClock.countingGeneration()
        localAtStart = {
            let networks = NetworkUtilities.LocalNetworks.current()
            return { networks.mayHold($0) }
        }
    }

    /// Test seam: replaces the check-host.net client, the ICMP probe (no ICMP socket is
    /// opened when one is given), the on-link evidence, the TCP probe and the name lookup.
    init(
        checkHost: CheckHostTraceroute,
        probe: Probe? = nil,
        linkStanding: @escaping Standing = NetworkUtilities.LinkEvidence.standing,
        tcpProbe: TCPProbe? = nil,
        nameOf: @escaping NameLookup = TracerouteService.reverseDNS,
        resolve: @escaping Resolve = ServiceUtilities.resolveHostnameSync,
        generation: JoinGeneration = JoinGeneration(),
        localAtStart: @escaping LocalAtStart = { { _ in false } }
    ) {
        self.generation = generation
        self.localAtStart = localAtStart
        self.resolve = resolve
        self.checkHost = checkHost
        self.probe = probe
        self.linkStanding = linkStanding
        tcpProbeOverride = tcpProbe
        self.nameOf = nameOf
    }

    // MARK: - Public API

    /// Performs a traceroute to the specified host.
    /// - Parameters:
    ///   - host: Target hostname or IP address
    ///   - maxHops: Maximum number of hops (default 30)
    ///   - timeout: Timeout per probe in seconds (default 2.0)
    /// - Returns: AsyncStream of TracerouteHop results
    public func trace(
        host: String,
        maxHops: Int? = nil,
        timeout: TimeInterval? = nil
    ) -> AsyncStream<TracerouteHop> {
        let effectiveMaxHops = maxHops ?? defaultMaxHops
        let effectiveTimeout = timeout ?? defaultTimeout

        let (stream, continuation) = AsyncStream.makeStream(of: TracerouteHop.self)
        lastTraceID += 1
        let traceID = lastTraceID
        let producer = Task {
            await performTrace(host: host, maxHops: effectiveMaxHops, timeout: effectiveTimeout, continuation: continuation)
            producers[traceID] = nil
        }
        producers[traceID] = producer
        // A consumer that stops listening (its task is cancelled, its view goes away)
        // ends this trace: no more probes, no more requests to a remote node.
        continuation.onTermination = { _ in producer.cancel() }
        return stream
    }

    /// Stops every trace under way.
    public func stop() async {
        for producer in producers.values {
            producer.cancel()
        }
        producers.removeAll()
    }

    // MARK: - Private Implementation

    /// Whether this trace should carry on: not stopped, and its consumer still listening.
    /// Both cancel the trace's own task.
    nonisolated private var isActive: Bool { !Task.isCancelled }

    private func performTrace(
        host: String,
        maxHops: Int,
        timeout: TimeInterval,
        continuation: AsyncStream<TracerouteHop>.Continuation
    ) async {
        defer { continuation.finish() }

        // What this device's network is, taken before the name is resolved: the address a
        // name resolves to belongs to the network it was resolved on.
        let generationAtStart = generation.value
        let mayBeLocalAtStart = localAtStart()

        // Resolve hostname to IP, off the actor: a stop during it is then seen as soon as
        // the answer is back, before anything is sent.
        let resolvedIP = await Self.resolved(host, by: resolve)
        guard isActive else { return }
        guard let targetIP = resolvedIP else {
            continuation.yield(TracerouteHop(
                hopNumber: 1,
                ipAddress: nil,
                hostname: host,
                times: [],
                isTimeout: true
            ))
            return
        }

        // Try ICMP traceroute first; fall back to HTTP (check-host.net) when ICMP
        // can't trace, then to TCP probing as last resort.
        //
        // iOS sandbox caveat: ICMPSocket() may succeed (SOCK_DGRAM/IPPROTO_ICMP is
        // allowed) but setsockopt(IP_TTL) can be silently ignored on some iOS builds,
        // causing TTL to remain at the system default (64) so the probe reaches the
        // destination at TTL=1 — the "only 1 hop" bug. So a TTL=1 peek comes first, and
        // an echo reply to it is believed only with evidence the target is on this device's
        // link (``NetworkUtilities/LinkEvidence``).
        // A loopback or private target means nothing to a remote node, so it is never
        // sent to check-host.net (#726).
        let remoteNodeCanReachTarget = CheckHostTraceroute.canReach(targetIP)
        var send = probe
        if send == nil, let socket = try? ICMPSocket() {
            send = { targetIP, ttl, timeout in await socket.sendProbe(to: targetIP, ttl: ttl, timeout: timeout) }
        }
        // What this device knows of the target is read before anything is sent and again
        // after each wait, because the network can change under a trace. The target is one
        // hop only if every reading says on-link, and is named to a remote node only if
        // every reading, up to the request, says elsewhere. A reading taken after the
        // network has changed at all (by the change counter, so leaving and coming back
        // counts) proves neither, and nor does "elsewhere" for an address that may have
        // been on the networks the trace started on.
        let vantage = Vantage { [linkStanding, generation] in
            let now = linkStanding(targetIP)
            guard generation.value == generationAtStart else { return .possiblyLocal }
            return now == .elsewhere && mayBeLocalAtStart(targetIP) ? .possiblyLocal : now
        }
        _ = vantage.reading()
        guard isActive else { return }
        let peekResponse = await send?(targetIP, 1, 1.5)
        // Stopped during the peek: nothing it found is shown, and nothing is asked of a remote node.
        guard isActive else { return }
        let onLink = vantage.reading() == .onLink

        // The target answered a TTL-1 probe with nothing to show it is on this device's
        // link: either setsockopt(IP_TTL) is being ignored, or the target really is one hop
        // away by a path that proves nothing (a tunnel, a route this device can't read).
        // The two can't be told apart, so ICMP is not used.
        var firstHopIsUnproven = false
        if let send, let peekResponse {
            switch peekResponse.kind {
            case .echoReply where onLink:
                continuation.yield(TracerouteHop(
                    hopNumber: 1,
                    ipAddress: peekResponse.sourceIP ?? targetIP,
                    hostname: host == targetIP ? nil : host,
                    times: [peekResponse.rtt],
                    isTimeout: false
                ))
                return
            case .echoReply:
                firstHopIsUnproven = true
            case .timeExceeded, .timeout, .error:
                // TTL=1 expired at a router, or nothing answered (some routers don't):
                // trace by ICMP. The trace holds its own TTL-1 answers to the same rule, and
                // from here the target is named to no remote node, whatever the trace finds.
                let request = TraceRequest(host: host, targetIP: targetIP, maxHops: maxHops, timeout: timeout)
                guard await !performICMPTrace(request, send: send, vantage: vantage, continuation: continuation), isActive else { return }
                Self.showNoRoute(to: host, continuation: continuation)
                return
            }
        }

        // A remote node is asked only about a target that is on none of this device's
        // networks and isn't sent into a tunnel. One that is on-link, or that may be local
        // though nothing proves it one hop away, is traced from here whatever its address
        // range (#726).
        if remoteNodeCanReachTarget, vantage.reading() == .elsewhere {
            // The node is given the address that passed those checks, never the name that
            // was typed: a name can be private, and can mean another address out there.
            let request = TraceRequest(host: host, targetIP: targetIP, maxHops: maxHops, timeout: timeout)
            guard await !performHTTPTracerouteFallback(request, vantage: vantage, continuation: continuation) else { return }
        } else if firstHopIsUnproven {
            // No remote node can reach a private target, and the TCP fallback relies on
            // IP_TTL like the peek, so it would only repeat "reached at hop 1". The trace
            // ends here.
            Self.showNoRoute(to: host, continuation: continuation)
            return
        }
        await performTCPFallback(
            host: host,
            targetIP: targetIP,
            maxHops: maxHops,
            timeout: timeout,
            vantage: vantage,
            continuation: continuation
        )
    }

    /// Ends a trace with one unanswered hop: it claims no route, and can't say why (#750).
    private static func showNoRoute(to host: String, continuation: AsyncStream<TracerouteHop>.Continuation) {
        continuation.yield(TracerouteHop(hopNumber: 1, ipAddress: nil, hostname: host, times: [], isTimeout: true))
    }

    private struct TraceRequest {
        let host: String
        let targetIP: String
        let maxHops: Int
        let timeout: TimeInterval
    }

    // MARK: - Real ICMP Traceroute

    /// Performs a real traceroute by sending ICMP echo requests with incrementing TTL.
    ///
    /// Algorithm:
    /// ```
    /// for ttl in 1...maxHops:
    ///     set IP_TTL = ttl
    ///     send 3 ICMP echo requests
    ///     collect responses:
    ///         Time Exceeded → router at this hop (extract source IP)
    ///         Echo Reply    → destination reached, stop
    ///         Timeout       → show * for this probe
    ///     yield TracerouteHop
    ///     if destination reached: break
    /// ```
    /// - Returns: `false`, with no hop shown, when the target answered at TTL 1 without
    ///   being on this device's link.
    private func performICMPTrace(
        _ request: TraceRequest,
        send: Probe,
        vantage: Vantage,
        continuation: AsyncStream<TracerouteHop>.Continuation
    ) async -> Bool {
        let (host, targetIP, timeout) = (request.host, request.targetIP, request.timeout)
        for ttl in 1...request.maxHops {
            guard isActive else { break }

            var probeTimes: [Double] = []
            var hopIP: String?
            var destinationReached = false

            // Send multiple probes per hop
            for _ in 0..<probesPerHop {
                guard isActive, let response = await send(targetIP, Int32(ttl), timeout) else { break }
                // Stopped while the probe was out: its answer is not shown.
                guard isActive else { return true }

                // The evidence is read again after every TTL-1 probe, answered or not: the
                // probe may have gone out, or been answered, on a different network.
                let standingAtTTL1 = ttl == 1 ? vantage.reading() : nil

                switch response.kind {
                case .echoReply where ttl == 1 && standingAtTTL1 != .onLink:
                    return false

                case .echoReply:
                    probeTimes.append(response.rtt)
                    hopIP = response.sourceIP ?? targetIP
                    destinationReached = true
                    // Destination confirmed — stop sending probes at this TTL.
                    // Continuing would send extra probes with the same TTL, producing
                    // additional echo replies that linger in the socket buffer and can
                    // be mis-matched by a later TTL's probes, causing the outer loop to
                    // terminate prematurely (the "only 1 hop" regression).

                case .timeExceeded(let routerIP, _):
                    probeTimes.append(response.rtt)
                    if hopIP == nil {
                        hopIP = routerIP
                    }

                case .timeout:
                    // No response for this probe — will show as missing time
                    break

                case .error:
                    break
                }

                guard !destinationReached else { break }
            }

            guard isActive else { return true }
            let allTimeout = probeTimes.isEmpty

            // Reverse DNS lookup for the hop IP (non-blocking, best-effort)
            var hostname: String?
            if let ip = hopIP {
                hostname = await nameOf(ip)
                // Stopped during the lookup: the hop is not shown.
                guard isActive else { return true }
                // Don't set hostname if it matches the original host (redundant)
                if hostname == host {
                    hostname = nil
                }
            }

            continuation.yield(TracerouteHop(
                hopNumber: ttl,
                ipAddress: hopIP,
                hostname: hostname,
                times: probeTimes,
                isTimeout: allTimeout
            ))

            guard !destinationReached else { break }
        }
        return true
    }

    // MARK: - HTTP Traceroute Fallback (check-host.net)

    /// Traces through check-host.net (see ``CheckHostTraceroute``).
    /// - Returns: `false`, with no hop shown, when the API failed or no hop within the
    ///   request's limit answered, so the caller can fall back to a TCP probe.
    private func performHTTPTracerouteFallback(
        _ request: TraceRequest,
        vantage: Vantage,
        continuation: AsyncStream<TracerouteHop>.Continuation
    ) async -> Bool {
        // The evidence is read once more where the request is sent: the network can change
        // between the decision to ask and the asking.
        let maySend: @Sendable () -> Bool = { !Task.isCancelled && vantage.reading() == .elsewhere }
        guard let hops = await checkHost.hops(to: request.targetIP, maySend: maySend, isRunning: { !Task.isCancelled }) else {
            return false
        }
        let shown = hops.filter { $0.hopNumber <= request.maxHops }
        guard shown.contains(where: { !$0.isTimeout }) else { return false }
        // The trace may have been stopped while the result was on its way.
        for hop in shown {
            guard isActive else { return false }
            continuation.yield(hop)
        }
        return true
    }

    // MARK: - TCP Fallback

    /// Multi-hop TCP traceroute for when ICMP sockets are unavailable (e.g., iOS Simulator,
    /// restricted sandbox). Sends TCP SYN probes with incrementing TTL values to the target.
    ///
    /// Intermediate routers that decrement TTL to zero send ICMP Time Exceeded back, but
    /// our TCP socket cannot receive that ICMP error — so intermediate hops show as timeouts
    /// (like `* * *` in standard traceroute output). When TTL is large enough to reach the
    /// destination, the connect() either succeeds or is refused (RST), revealing the endpoint.
    ///
    /// This is the same behaviour as `tcptraceroute` on macOS/Linux: timeouts for intermediate
    /// routers that don't respond to TCP, real RTT when the destination is reached.
    nonisolated private func performTCPFallback(
        host: String,
        targetIP: String,
        maxHops: Int,
        timeout: TimeInterval,
        vantage: Vantage,
        continuation: AsyncStream<TracerouteHop>.Continuation
    ) async {
        // Try port 443 first; common ports most likely to elicit a reply at the destination
        let port: UInt16 = 443

        for ttl in 1...maxHops {
            guard isActive else { break }

            var probeTimes: [Double] = []
            var destinationReached = false

            // Send probesPerHop probes at this TTL, matching standard traceroute behaviour
            for _ in 0..<probesPerHop {
                // A probe blocks until it is answered or times out; no more are sent once
                // the trace is stopped.
                guard isActive else { break }
                let result = tcpProbeOverride?(targetIP, Int32(ttl))
                    ?? tcpProbe(host: targetIP, port: port, timeout: timeout, ttl: Int32(ttl))
                guard isActive else { break }
                switch result {
                case .connected(let rtt), .refused(let rtt):
                    probeTimes.append(rtt)
                    destinationReached = true
                    // Each TTL-1 answer is weighed as it comes in: the readings combine,
                    // so one taken while the target was elsewhere is not forgotten.
                    if ttl == 1 {
                        _ = vantage.reading()
                    }
                case .timeout, .error:
                    // Intermediate hop dropped packet (TTL expired) or no response — keep going
                    break
                }
            }

            // Stopped while the probes were out: what they found is not shown.
            guard isActive else { break }

            // Reached at TTL 1 without being on this device's link: the probe wasn't held to
            // one hop, or the target is one hop through a tunnel. A TCP probe can't tell
            // which, so no route is claimed.
            // The evidence is read again now the answer is in.
            if destinationReached, ttl == 1, vantage.reading() != .onLink {
                Self.showNoRoute(to: host, continuation: continuation)
                break
            }

            let allTimeout = probeTimes.isEmpty

            continuation.yield(TracerouteHop(
                hopNumber: ttl,
                // We can only identify the destination IP; intermediate routers are unknown via TCP
                ipAddress: destinationReached ? targetIP : nil,
                hostname: destinationReached && host != targetIP ? host : nil,
                times: probeTimes,
                isTimeout: allTimeout
            ))

            guard !destinationReached else { break }
        }
    }

    // MARK: - TCP Probe

    /// Attempts a TCP connection to measure reachability and latency.
    ///
    /// - Parameters:
    ///   - host: IPv4 address string of the target.
    ///   - port: TCP port to connect to.
    ///   - timeout: How long to wait for the connect to complete.
    ///   - ttl: Optional IP TTL to set before connecting. Pass a value ≥ 1 for
    ///     traceroute-style probing — the packet will be dropped by the router at
    ///     that hop count, causing a timeout here while routers along the path
    ///     see (and silently discard) the probe.
    nonisolated private func tcpProbe(
        host: String,
        port: UInt16,
        timeout: TimeInterval,
        ttl: Int32? = nil
    ) -> TCPProbeResult {
        let startTime = ContinuousClock.now

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return .error }

        // Set IP TTL before connecting when performing traceroute probes
        if let ttlValue = ttl {
            var ttlOption = ttlValue
            // A probe sent with the default TTL would reach the target at any hop.
            guard setsockopt(fd, IPPROTO_IP, IP_TTL, &ttlOption, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                close(fd)
                return .error
            }
        }

        // Set non-blocking
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            close(fd)
            return .error
        }

        // Initiate non-blocking connect
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if connectResult == 0 {
            let elapsed = ContinuousClock.now - startTime
            let rtt = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            close(fd)
            return .connected(rtt)
        }

        guard errno == EINPROGRESS else {
            close(fd)
            return .error
        }

        // Use poll to wait for connect with timeout
        let timeoutMs = Int32(timeout * 1000)
        var pollFd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollResult = poll(&pollFd, 1, timeoutMs)

        let elapsed = ContinuousClock.now - startTime
        let rtt = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

        if pollResult <= 0 {
            close(fd)
            return .timeout
        }

        // Check if connection succeeded or was refused
        var connectError: Int32 = 0
        var errorLen = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &connectError, &errorLen)
        close(fd)

        if connectError == 0 {
            return .connected(rtt)
        } else if connectError == ECONNREFUSED {
            return .refused(rtt)
        } else {
            return .timeout
        }
    }
}

// MARK: - DNS Resolution

extension TracerouteService {
    /// Resolves `host` away from the actor, which a blocking lookup would otherwise hold.
    nonisolated private static func resolved(_ host: String, by resolve: Resolve) async -> String? {
        resolve(host)
    }

    /// Reverse DNS lookup for a hop IP address. Returns the hostname if available.
    static func reverseDNS(_ ipAddress: String) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var addr = sockaddr_in()
                addr.sin_family = sa_family_t(AF_INET)
                inet_pton(AF_INET, ipAddress, &addr.sin_addr)

                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))

                let result = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                        getnameinfo(
                            sockaddrPtr,
                            socklen_t(MemoryLayout<sockaddr_in>.size),
                            &hostname,
                            socklen_t(hostname.count),
                            nil, 0, 0
                        )
                    }
                }

                if result == 0 {
                    let name = String(bytes: hostname.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, encoding: .utf8)
                    // Don't return the IP address itself as a "hostname"
                    if let name, name != ipAddress {
                        continuation.resume(returning: name)
                    } else {
                        continuation.resume(returning: nil)
                    }
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

// MARK: - What a trace knows of its target

/// What one trace has learned of its target's standing: each new reading is combined
/// with those before it, and they stand only where they all agree.
private final class Vantage: Sendable {
    private let read: @Sendable () -> NetworkUtilities.LinkStanding
    private let agreed = Mutex<NetworkUtilities.LinkStanding?>(nil)

    init(read: @escaping @Sendable () -> NetworkUtilities.LinkStanding) {
        self.read = read
    }

    /// Takes a reading now. What every reading so far says, or else no more than that
    /// the target may be local.
    func reading() -> NetworkUtilities.LinkStanding {
        let now = read()
        return agreed.withLock { agreed in
            let standing = agreed.map { $0 == now ? $0 : .possiblyLocal } ?? now
            agreed = standing
            return standing
        }
    }
}

// MARK: - TCP probe result

enum TCPProbeResult: Sendable {
    /// Connected; round-trip time in milliseconds.
    case connected(Double)
    /// The host answered with a reset: still reached.
    case refused(Double)
    case timeout
    case error
}
