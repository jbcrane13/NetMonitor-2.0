import Foundation
import Network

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

    public private(set) var isRunning = false

    // MARK: - Initialization

    private let checkHost: CheckHostTraceroute
    private let probe: Probe?
    private let isOnLink: OnLink
    private let tcpProbeOverride: TCPProbe?
    private let nameOf: NameLookup

    /// One ICMP probe of a target with a TTL; nil when no ICMP socket opens.
    typealias Probe = @Sendable (_ targetIP: String, _ ttl: Int32, _ timeout: TimeInterval) async -> ICMPResponse?
    /// The name of a hop's address, when it has one.
    typealias NameLookup = @Sendable (_ ipAddress: String) async -> String?
    /// Whether there is evidence a target is on a link this device is on.
    typealias OnLink = @Sendable (_ targetIP: String) -> Bool
    /// One TCP probe of a target with a TTL.
    typealias TCPProbe = @Sendable (_ targetIP: String, _ ttl: Int32) -> TCPProbeResult

    public init() {
        checkHost = CheckHostTraceroute()
        probe = nil
        isOnLink = LinkEvidence.isOnLink
        tcpProbeOverride = nil
        nameOf = Self.reverseDNS
    }

    /// Test seam: replaces the check-host.net client, the ICMP probe (no ICMP socket is
    /// opened when one is given), the on-link evidence, the TCP probe and the name lookup.
    init(
        checkHost: CheckHostTraceroute,
        probe: Probe? = nil,
        isOnLink: @escaping OnLink = LinkEvidence.isOnLink,
        tcpProbe: TCPProbe? = nil,
        nameOf: @escaping NameLookup = TracerouteService.reverseDNS
    ) {
        self.checkHost = checkHost
        self.probe = probe
        self.isOnLink = isOnLink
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

        return AsyncStream { continuation in
            Task {
                await self.performTrace(
                    host: host,
                    maxHops: effectiveMaxHops,
                    timeout: effectiveTimeout,
                    continuation: continuation
                )
            }
        }
    }

    /// Stops the current traceroute operation.
    public func stop() async {
        isRunning = false
    }

    // MARK: - Private Implementation

    private func performTrace(
        host: String,
        maxHops: Int,
        timeout: TimeInterval,
        continuation: AsyncStream<TracerouteHop>.Continuation
    ) async {
        isRunning = true
        defer {
            isRunning = false
            continuation.finish()
        }

        // Resolve hostname to IP
        let resolvedIP = resolveHostname(host)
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
        // link (``LinkEvidence``).
        // A loopback or private target means nothing to a remote node, so it is never
        // sent to check-host.net (#726).
        let remoteNodeCanReachTarget = CheckHostTraceroute.canReach(targetIP)
        var send = probe
        if send == nil, let socket = try? ICMPSocket() {
            send = { targetIP, ttl, timeout in await socket.sendProbe(to: targetIP, ttl: ttl, timeout: timeout) }
        }
        let peekResponse = await send?(targetIP, 1, 1.5)
        // Stopped during the peek: nothing it found is shown, and nothing is asked of a remote node.
        guard isRunning else { return }
        let onLink = isOnLink(targetIP)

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
                // trace by ICMP. The trace holds its own TTL-1 answers to the same rule.
                let request = TraceRequest(host: host, targetIP: targetIP, maxHops: maxHops, timeout: timeout)
                guard await !performICMPTrace(request, send: send, onLink: onLink, continuation: continuation), isRunning else { return }
                firstHopIsUnproven = true
            }
        }

        // An on-link target is traced from here whatever its address range (#726).
        if remoteNodeCanReachTarget, !onLink {
            guard await !performHTTPTracerouteFallback(host: host, maxHops: maxHops, continuation: continuation) else { return }
        } else if firstHopIsUnproven {
            // No remote node can reach a private target, and the TCP fallback relies on
            // IP_TTL like the peek, so it would only repeat "reached at hop 1". The trace
            // ends with one unanswered hop: it claims no route, and can't say why (#750).
            continuation.yield(TracerouteHop(hopNumber: 1, ipAddress: nil, hostname: host, times: [], isTimeout: true))
            return
        }
        await performTCPFallback(
            host: host,
            targetIP: targetIP,
            maxHops: maxHops,
            timeout: timeout,
            onLink: onLink,
            continuation: continuation
        )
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
    ///   being on this device's link: the caller falls back as it does for the peek.
    private func performICMPTrace(
        _ request: TraceRequest,
        send: Probe,
        onLink: Bool,
        continuation: AsyncStream<TracerouteHop>.Continuation
    ) async -> Bool {
        let (host, targetIP, timeout) = (request.host, request.targetIP, request.timeout)
        for ttl in 1...request.maxHops {
            guard isRunning else { break }

            var probeTimes: [Double] = []
            var hopIP: String?
            var destinationReached = false

            // Send multiple probes per hop
            for _ in 0..<probesPerHop {
                guard isRunning, let response = await send(targetIP, Int32(ttl), timeout) else { break }

                switch response.kind {
                case .echoReply where ttl == 1 && !onLink:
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

            let allTimeout = probeTimes.isEmpty

            // Reverse DNS lookup for the hop IP (non-blocking, best-effort)
            var hostname: String?
            if let ip = hopIP {
                hostname = await nameOf(ip)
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
    /// - Returns: `true` if at least one hop was yielded, `false` if the API failed
    ///   so the caller can fall back to a TCP probe.
    private func performHTTPTracerouteFallback(
        host: String,
        maxHops: Int,
        continuation: AsyncStream<TracerouteHop>.Continuation
    ) async -> Bool {
        guard let hops = await checkHost.hops(to: host, isRunning: { await self.isRunning }) else {
            return false
        }
        // The trace may have been stopped while the result was on its way.
        for hop in hops where hop.hopNumber <= maxHops {
            guard isRunning else { return false }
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
        onLink: Bool,
        continuation: AsyncStream<TracerouteHop>.Continuation
    ) async {
        // Try port 443 first; common ports most likely to elicit a reply at the destination
        let port: UInt16 = 443

        for ttl in 1...maxHops {
            // Check actor-isolated `isRunning` without blocking the cooperative pool
            let running = await self.isRunning
            guard running else { break }

            var probeTimes: [Double] = []
            var destinationReached = false

            // Send probesPerHop probes at this TTL, matching standard traceroute behaviour
            for _ in 0..<probesPerHop {
                let result = tcpProbeOverride?(targetIP, Int32(ttl))
                    ?? tcpProbe(host: targetIP, port: port, timeout: timeout, ttl: Int32(ttl))
                switch result {
                case .connected(let rtt), .refused(let rtt):
                    probeTimes.append(rtt)
                    destinationReached = true
                case .timeout, .error:
                    // Intermediate hop dropped packet (TTL expired) or no response — keep going
                    break
                }
            }

            // Reached at TTL 1 without being on this device's link: the probe wasn't held to
            // one hop, or the target is one hop through a tunnel. A TCP probe can't tell
            // which, so no route is claimed.
            if destinationReached, ttl == 1, !onLink {
                continuation.yield(TracerouteHop(hopNumber: 1, ipAddress: nil, hostname: host, times: [], isTimeout: true))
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

    // MARK: - DNS Resolution

    nonisolated private func resolveHostname(_ hostname: String) -> String? {
        ServiceUtilities.resolveHostnameSync(hostname)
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

// MARK: - TCP probe result

enum TCPProbeResult: Sendable {
    /// Connected; round-trip time in milliseconds.
    case connected(Double)
    /// The host answered with a reset: still reached.
    case refused(Double)
    case timeout
    case error
}

// MARK: - Link evidence

/// One IPv4 address of an interface that is up.
struct InterfaceAddress: Sendable, Equatable {
    var address: UInt32
    var netmask: UInt32
    /// The far end of a point-to-point link.
    var peer: UInt32?
    var isPointToPoint = false
}

/// What this device knows about how it would reach a target, and what that proves.
///
/// A target is on a link this device is on, one hop away, only when all of this holds:
/// - the kernel sends to it from an interface's own address (the route it selected uses
///   that interface);
/// - the target is in that interface's subnet or, for a point-to-point interface, is one
///   of the link's two ends. A tunnel's netmask and routes say what is sent into it, not
///   what is at its far end;
/// - exactly one interface has that address (two that share it can't be told apart);
/// - the routing table can be read and lists at least one route through a gateway, and
///   none that is at least as specific as the link's own route covers the target. An
///   empty table is not taken as proof of a network with no router: a sandbox can hide it.
///
/// Loopback needs none of it. Anything else is unknown, not a hop count: when the source
/// address or the routing table can't be read, nothing is claimed. It cannot show a mesh
/// VPN peer is one hop away (it is on no interface's subnet), so such a peer is unknown too.
struct LinkEvidence: Sendable {
    var interfaces: [InterfaceAddress]
    /// The address the kernel sends from to reach the target; nil when it couldn't be learned.
    var source: UInt32?
    /// The routes that go through a gateway; nil when the routing table couldn't be read.
    var gatewayRoutes: [NetworkUtilities.GatewayRoute]?

    func isOnLink(_ ipv4: String) -> Bool {
        guard let target = NetworkUtilities.ipv4ToUInt32(ipv4) else { return false }
        // 127.0.0.0/8 never leaves the device.
        if target >> 24 == 127 {
            return true
        }
        guard let source, let gatewayRoutes, !gatewayRoutes.isEmpty else { return false }
        let sending = interfaces.filter { $0.address == source }
        guard let interface = sending.first, sending.count == 1 else { return false }
        let linkMask: UInt32
        if interface.isPointToPoint {
            guard target == interface.address || target == interface.peer else { return false }
            linkMask = .max
        } else {
            guard target & interface.netmask == interface.address & interface.netmask else { return false }
            linkMask = interface.netmask
        }
        return !gatewayRoutes.contains { route in
            route.netmask.nonzeroBitCount >= linkMask.nonzeroBitCount && target & route.netmask == route.destination & route.netmask
        }
    }

    /// The evidence this device has now for `ipv4`.
    static func isOnLink(_ ipv4: String) -> Bool {
        LinkEvidence(interfaces: currentInterfaces(), source: selectedSource(for: ipv4), gatewayRoutes: NetworkUtilities.gatewayRoutes())
            .isOnLink(ipv4)
    }

    /// The address the kernel would send from to reach `ipv4`: connecting a UDP socket picks
    /// the route and sends nothing.
    static func selectedSource(for ipv4: String) -> UInt32? {
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = UInt16(33434).bigEndian
        guard inet_pton(AF_INET, ipv4, &target.sin_addr) == 1 else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard connected == 0, named == 0, local.sin_addr.s_addr != 0 else { return nil }
        return UInt32(bigEndian: local.sin_addr.s_addr)
    }

    /// Every IPv4 address of every interface that is up, bar loopback.
    static func currentInterfaces() -> [InterfaceAddress] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        func ipv4(_ address: UnsafeMutablePointer<sockaddr>?) -> UInt32? {
            address.map { UInt32(bigEndian: UnsafeRawPointer($0).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr) }
        }

        var addresses: [InterfaceAddress] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            let flags = Int32(interface.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  interface.ifa_addr?.pointee.sa_family == UInt8(AF_INET),
                  let address = ipv4(interface.ifa_addr), let netmask = ipv4(interface.ifa_netmask)
            else { continue }
            let isPointToPoint = flags & IFF_POINTOPOINT != 0
            addresses.append(InterfaceAddress(
                address: address, netmask: netmask, peer: isPointToPoint ? ipv4(interface.ifa_dstaddr) : nil, isPointToPoint: isPointToPoint
            ))
        }
        return addresses
    }
}
