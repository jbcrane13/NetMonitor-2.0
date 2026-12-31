import Foundation
import Network
import os
import Synchronization

/// Service for performing real ICMP traceroute using non-privileged BSD sockets.
///
/// Uses `SOCK_DGRAM/IPPROTO_ICMP` with incrementing TTL values. When a router
/// decrements TTL to zero, it returns an ICMP Time Exceeded message revealing
/// its IP address. When the destination is reached, it returns an Echo Reply.
///
/// Without an ICMP socket, a TCP connection says whether the target answers.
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

    /// Every IPv4 address a host name stands for, in the resolver's order. The first is traced.
    typealias Resolve = @Sendable (_ host: String) -> [String]
    /// Reads this device's networks once, and answers whether an address may be on them.
    typealias LocalAtStart = @Sendable () -> @Sendable (_ ipv4: String) -> Bool
    /// One ICMP probe of a target with a TTL; nil when no ICMP socket opens.
    typealias Probe = @Sendable (_ targetIP: String, _ ttl: Int32, _ timeout: TimeInterval) async -> ICMPResponse?
    /// The name of a hop's address, when it has one.
    typealias NameLookup = @Sendable (_ ipAddress: String) async -> String?
    /// What this device knows about how near a target is.
    typealias Standing = @Sendable (_ targetIP: String) -> NetworkUtilities.LinkStanding
    /// One TCP connection to a target.
    typealias TCPProbe = @Sendable (_ targetIP: String) -> TCPProbeResult

    public init() {
        checkHost = CheckHostTraceroute()
        probe = nil
        linkStanding = NetworkUtilities.LinkEvidence.standing
        tcpProbeOverride = nil
        nameOf = Self.reverseDNS
        resolve = ServiceUtilities.resolveIPv4AddressesSync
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
        resolve: @escaping Resolve = ServiceUtilities.resolveIPv4AddressesSync,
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
    /// - Returns: each hop, or that the route is unknown. Nothing is sent to anyone but the target and the DNS server.
    public func trace(
        host: String,
        maxHops: Int? = nil,
        timeout: TimeInterval? = nil
    ) -> AsyncStream<TraceEvent> {
        let effectiveMaxHops = maxHops ?? defaultMaxHops
        let effectiveTimeout = timeout ?? defaultTimeout

        let (stream, continuation) = AsyncStream.makeStream(of: TraceEvent.self)
        let (firstRead, read) = AsyncStream.makeStream(of: Void.self)
        lastTraceID += 1
        let traceID = lastTraceID
        let producer = Task {
            // Nothing is looked up or sent until a consumer that hasn't been stopped reads (#938).
            for await _ in firstRead { break }
            await performTrace(host: host, maxHops: effectiveMaxHops, timeout: effectiveTimeout, continuation: continuation)
            producers[traceID] = nil
        }
        producers[traceID] = producer
        // A consumer that stops listening (its task is cancelled, its view goes away)
        // ends this trace: no more probes.
        continuation.onTermination = { _ in producer.cancel() }
        return AsyncStream(unfolding: {
            read.yield()
            return await stream.first { _ in true }
        }, onCancel: { producer.cancel() })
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
        continuation: AsyncStream<TraceEvent>.Continuation
    ) async {
        defer { continuation.finish() }

        let target = await target(host)
        guard isActive else { return }
        guard let target else {
            continuation.yield(.routeUnknown(responseTime: nil, canAskRemote: false))
            return
        }
        let request = TraceRequest(host: host, target: target, maxHops: maxHops, timeout: timeout)

        // iOS sandbox caveat: ICMPSocket() may succeed (SOCK_DGRAM/IPPROTO_ICMP is
        // allowed) but setsockopt(IP_TTL) can be silently ignored on some iOS builds,
        // causing TTL to remain at the system default (64) so the probe reaches the
        // destination at TTL=1 — the "only 1 hop" bug. So a TTL=1 peek comes first, and
        // an echo reply to it is believed only with evidence the target is on this device's
        // link (``NetworkUtilities/LinkEvidence``).
        var send = probe
        if send == nil, let socket = try? ICMPSocket() {
            send = { targetIP, ttl, timeout in await socket.sendProbe(to: targetIP, ttl: ttl, timeout: timeout) }
        }
        _ = target.vantage.reading()
        guard isActive else { return }
        let peekResponse = await send?(target.ip, 1, 1.5)
        // Stopped during the peek: nothing it found is shown.
        guard isActive else { return }

        if let send, let peekResponse {
            if case .echoReply = peekResponse.kind {
                answer(of: request, from: peekResponse.sourceIP, times: [peekResponse.rtt]).forEach { continuation.yield($0) }
            } else {
                // TTL=1 expired at a router, or nothing answered (some routers don't):
                // trace by ICMP. What it finds is shown, and the trace ends there.
                // A router that answered this probe is hop 1, also when it answers none of the next ones (#811).
                var router: (String?, [Double]) = (nil, [])
                if case .timeExceeded(let routerIP, _) = peekResponse.kind { router = (routerIP, [peekResponse.rtt]) }
                let isAnswered = await performICMPTrace(request, router: router, send: send, continuation: continuation)
                if isActive, !isAnswered { continuation.yield(unknown(request, responseTime: nil)) }
            }
            return
        }
        let time = await tcpResponseTime(target.ip, timeout: timeout)
        guard isActive else { return }
        (time.map { answer(of: request, from: nil, times: [$0]) } ?? [unknown(request, responseTime: nil)]).forEach { continuation.yield($0) }
    }

    private struct TraceRequest {
        let host: String
        let target: Target
        let maxHops: Int
        let timeout: TimeInterval
    }

    /// What the target's answer to a probe that should have gone one hop says: that it is one hop away only if
    /// every reading says on-link. Otherwise either the hop limit was ignored, or it really is one hop away by a path
    /// that proves nothing (a tunnel, a route this device can't read), and the two can't be told apart.
    private func answer(of request: TraceRequest, from source: String?, times: [Double]) -> [TraceEvent] {
        guard request.target.vantage.reading() == .onLink else { return [unknown(request, responseTime: times.last)] }
        let ip = request.target.ip
        let hop = TracerouteHop(hopNumber: 1, ipAddress: source ?? ip, hostname: request.host == ip ? nil : request.host, times: times)
        return [.hop(hop), .ended(.target)]
    }

    private func unknown(_ request: TraceRequest, responseTime: Double?) -> TraceEvent {
        .routeUnknown(responseTime: responseTime, canAskRemote: request.target.mayBeSent)
    }

    // MARK: - What may be sent

    /// A name or address looked up, with what this device knows of how near it is.
    private struct Target {
        let addresses: [String]
        let vantage: Vantage
        var ip: String { addresses[0] }

        /// Whether a remote node may be told of it now. A loopback or private address means nothing to a remote node, so it is
        /// never sent (#726). Nor is a name with one among its other addresses: the node looks the name up again. And it must be
        /// on none of this device's networks at every reading, whatever its address range.
        var mayBeSent: Bool {
            addresses.allSatisfy(CheckHostTraceroute.canReach) && vantage.reading() == .elsewhere
        }
    }

    /// Looks `host` up; nil when it has no address or the task was stopped.
    ///
    /// What this device knows of the target is read before anything is sent and again after each wait, because the network can
    /// change meanwhile. A reading taken after the network has changed at all (by the change counter, so leaving and coming
    /// back counts) proves nothing, and nor does "elsewhere" while any of the name's addresses may be on this device's
    /// networks, then or now.
    private func target(_ host: String) async -> Target? {
        // Taken before the name is resolved: the address a name resolves to belongs to the network it was resolved on.
        let generationAtStart = generation.value
        let mayBeLocalAtStart = localAtStart()
        // Off the actor: a stop during it is then seen as soon as the answer is back, before anything is sent.
        let addresses = await Self.resolved(host, by: resolve)
        guard isActive, let ip = addresses.first else { return nil }
        return Target(addresses: addresses, vantage: Vantage { [linkStanding, generation, networks = localAtStart] in
            let now = linkStanding(ip)
            let mayBeLocalNow = networks()
            guard generation.value == generationAtStart else { return .possiblyLocal }
            return now == .elsewhere && addresses.contains { mayBeLocalAtStart($0) || mayBeLocalNow($0) } ? .possiblyLocal : now
        })
    }

    /// A DNS name's case, and a dot at its end, make no difference.
    private static func comparable(_ name: String) -> String { (name.hasSuffix(".") ? String(name.dropLast()) : name).lowercased() }

    /// Asks one check-host.net node for its route to `host` (see ``CheckHostTraceroute``). Nothing is carried over from an earlier
    /// trace: the name is looked up again, and every check runs afresh and once more where the request is sent.
    public func traceRemotely(host: String, maxHops: Int) async -> RemoteTrace {
        guard let target = await target(host) else { return .noAddress }
        guard target.mayBeSent else { return .notSent }
        // Only a request that never went out may be called "not sent": the network can also change while its answer is awaited.
        let wasSent = OSAllocatedUnfairLock(initialState: false)
        // The node is given what was typed. The address a name resolved to can be this
        // network's own DNS answer, which is nobody else's business.
        let route = await checkHost.route(to: host, maySend: {
            guard !Task.isCancelled, target.mayBeSent else { return false }
            wasSent.withLock { $0 = true }
            return true
        }, isRunning: { !Task.isCancelled })
        guard let route else { return wasSent.withLock { $0 } ? .failed : .notSent }
        let hops = route.hops.filter { $0.hopNumber <= maxHops }
        // A node's route can stop at its own hop limit too: only the host's own address or name shows that it got there.
        let isNamed = hops.last?.hostname.map(Self.comparable) == Self.comparable(host)
        let isAtTarget = isNamed || hops.last?.ipAddress.map(target.addresses.contains) == true
        let end: TraceEnd? = hops.count < route.hops.count ? .hopLimit(maxHops) : isAtTarget ? .target : nil
        return .route(hops, place: route.place, end: end)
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
    /// - Parameter router: who answered the probe at TTL 1 sent before these, and in what time.
    /// - Returns: whether anyone answered.
    private func performICMPTrace(
        _ request: TraceRequest,
        router: (String?, [Double]),
        send: Probe,
        continuation: AsyncStream<TraceEvent>.Continuation
    ) async -> Bool {
        let (host, targetIP, timeout) = (request.host, request.target.ip, request.timeout)
        var anyoneAnswered = false
        for ttl in 1...request.maxHops {
            guard isActive else { break }

            var probeTimes: [Double] = []
            var hopIP: String?
            var destinationReached = false

            // Send multiple probes per hop
            for _ in 0..<probesPerHop {
                guard isActive, let response = await send(targetIP, Int32(ttl), timeout) else { break }
                // Stopped while the probe was out: its answer is not shown.
                guard isActive else { return anyoneAnswered }

                switch response.kind {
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
                    hopIP = hopIP ?? routerIP

                case .timeout:
                    // No response for this probe — will show as missing time
                    break

                case .error:
                    break
                }

                guard !destinationReached else { break }
            }

            guard isActive else { return anyoneAnswered }
            (hopIP, probeTimes) = ttl == 1 && probeTimes.isEmpty ? router : (hopIP, probeTimes)
            let allTimeout = probeTimes.isEmpty
            anyoneAnswered = anyoneAnswered || !allTimeout

            // Reverse DNS lookup for the hop IP (non-blocking, best-effort)
            var hostname: String?
            if let ip = hopIP {
                hostname = await nameOf(ip)
                // Stopped during the lookup: the hop is not shown.
                guard isActive else { return anyoneAnswered }
                // Don't set hostname if it matches the original host (redundant)
                if hostname == host {
                    hostname = nil
                }
            }

            let hop = TracerouteHop(hopNumber: ttl, ipAddress: hopIP, hostname: hostname, times: probeTimes, isTimeout: allTimeout)
            // At TTL 1 the first probe was lost, and this echo proves no more than its echo would have (#815).
            let end = destinationReached && ttl == 1 ? answer(of: request, from: hopIP, times: probeTimes) : [.hop(hop), .ended(.target)]
            (destinationReached ? end : [.hop(hop)]).forEach { continuation.yield($0) }

            guard !destinationReached else { return true }
        }
        if isActive { continuation.yield(.ended(.hopLimit(request.maxHops))) }
        return anyoneAnswered
    }

    // MARK: - No ICMP socket

    /// How long the target took to accept or refuse a TCP connection, in milliseconds; nil when it did neither. It says that the
    /// target answers, not how far away it is.
    nonisolated private func tcpResponseTime(_ targetIP: String, timeout: TimeInterval) async -> Double? {
        // As many tries as at a hop: a device can miss the first. The trace can be stopped before each, also on the way here,
        // off the actor: then nothing more is sent.
        for _ in 0..<probesPerHop where isActive {
            // Port 443: the one most likely to be answered.
            switch tcpProbeOverride?(targetIP) ?? tcpProbe(host: targetIP, port: 443, timeout: timeout) {
            case .connected(let time), .refused(let time): return time
            case .timeout, .error: continue
            }
        }
        return nil
    }

    // MARK: - TCP Probe

    /// Attempts a TCP connection to measure reachability and latency.
    ///
    /// - Parameters:
    ///   - host: IPv4 address string of the target.
    ///   - port: TCP port to connect to.
    ///   - timeout: How long to wait for the connect to complete.
    nonisolated private func tcpProbe(
        host: String,
        port: UInt16,
        timeout: TimeInterval
    ) -> TCPProbeResult {
        let startTime = ContinuousClock.now

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return .error }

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
    /// A trace stopped by now looks nothing up (#938).
    nonisolated private static func resolved(_ host: String, by resolve: Resolve) async -> [String] {
        Task.isCancelled ? [] : resolve(host)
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
