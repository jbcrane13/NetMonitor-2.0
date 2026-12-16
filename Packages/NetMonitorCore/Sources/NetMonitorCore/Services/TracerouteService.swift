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
    private let peek: Peek?
    private let connectedNetworks: @Sendable () -> [NetworkUtilities.IPv4Network]

    /// The TTL-1 probe's answer for a target.
    typealias Peek = @Sendable (_ targetIP: String) async -> ICMPResponse

    public init() {
        checkHost = CheckHostTraceroute()
        peek = nil
        connectedNetworks = Self.connectedIPv4Networks
    }

    /// Test seam: replaces the check-host.net client, the TTL-1 probe (no ICMP socket is
    /// opened when one is given) and the networks this device is directly connected to.
    init(
        checkHost: CheckHostTraceroute,
        peek: Peek? = nil,
        connectedNetworks: @escaping @Sendable () -> [NetworkUtilities.IPv4Network] = TracerouteService.connectedIPv4Networks
    ) {
        self.checkHost = checkHost
        self.peek = peek
        self.connectedNetworks = connectedNetworks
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
        // sockets are unavailable, then to TCP probing as last resort.
        //
        // iOS sandbox caveat: ICMPSocket() may succeed (SOCK_DGRAM/IPPROTO_ICMP is
        // allowed) but setsockopt(IP_TTL) can be silently ignored on some iOS builds,
        // causing TTL to remain at the system default (64) so the probe reaches the
        // destination at TTL=1 — the "only 1 hop" bug. Detect this by checking
        // whether the first probe returned echoReply (destination reached) at TTL=1:
        // if so, TTL setting is broken and we fall through to the HTTP fallback.
        var icmpSucceeded = false
        // A loopback or private target means nothing to a remote node, so it is never
        // sent to check-host.net (#726).
        let remoteNodeCanReachTarget = CheckHostTraceroute.canReach(targetIP)
        let socket = peek == nil ? try? ICMPSocket() : nil
        // Peek: send a TTL=1 probe and check if we get Time Exceeded back.
        // If we get echoReply at TTL=1, the packet bypassed TTL limiting → ICMP
        // is unusable for traceroute on this device; fall through to HTTP fallback.
        var peekResponse: ICMPResponse?
        if let peek {
            peekResponse = await peek(targetIP)
        } else if let socket {
            peekResponse = await socket.sendProbe(to: targetIP, ttl: 1, timeout: 1.5)
        }
        if let peekResponse {
            switch (peekResponse.kind, socket) {
            case (.timeExceeded, let socket?):
                // TTL=1 correctly expired at a router — ICMP traceroute is working.
                // Restart the full trace (the peek consumed TTL=1 but we'll re-send it).
                icmpSucceeded = true
                await performICMPTrace(
                    socket: socket,
                    host: host,
                    targetIP: targetIP,
                    maxHops: maxHops,
                    timeout: timeout,
                    continuation: continuation
                )
            case (.echoReply, _) where isDirectlyConnected(targetIP):
                // A target on a network this device is connected to answers at TTL=1
                // because it is one hop away.
                icmpSucceeded = true
                continuation.yield(TracerouteHop(
                    hopNumber: 1,
                    ipAddress: peekResponse.sourceIP ?? targetIP,
                    hostname: host == targetIP ? nil : host,
                    times: [peekResponse.rtt],
                    isTimeout: false
                ))
            case (.echoReply, _) where !remoteNodeCanReachTarget:
                // A private target beyond a router answered at TTL=1, so this device
                // ignores IP_TTL and can't trace the route itself. A remote node can't
                // reach the target, and the TCP fallback relies on IP_TTL too: it would
                // report the target as hop 1. The trace ends with one unanswered hop,
                // which claims no route but doesn't say why (#747).
                icmpSucceeded = true
                continuation.yield(TracerouteHop(hopNumber: 1, ipAddress: nil, hostname: host, times: [], isTimeout: true))
            case (.echoReply, _):
                // Destination replied at TTL=1 — setsockopt(IP_TTL) is being ignored.
                // Fall through to HTTP fallback below.
                icmpSucceeded = false
            case (_, let socket?):
                // Timeout/error at TTL=1 on a local network is suspicious but possible
                // (some routers don't respond). Give ICMP a chance anyway.
                icmpSucceeded = true
                await performICMPTrace(
                    socket: socket,
                    host: host,
                    targetIP: targetIP,
                    maxHops: maxHops,
                    timeout: timeout,
                    continuation: continuation
                )
            case (_, nil):
                // Only a test's peek has no socket to trace with.
                break
            }
        }

        // Remaining case (#747): with no ICMP socket nothing shows whether this device honours
        // IP_TTL, so a private target beyond a router still goes to the TCP fallback, which
        // reports it as hop 1 if the device ignores IP_TTL.
        if !icmpSucceeded {
            let httpSucceeded = remoteNodeCanReachTarget
                ? await performHTTPTracerouteFallback(host: host, continuation: continuation)
                : false
            if !httpSucceeded {
                await performTCPFallback(
                    host: host,
                    targetIP: targetIP,
                    maxHops: maxHops,
                    timeout: timeout,
                    continuation: continuation
                )
            }
        }
    }

    // MARK: - Connected Networks

    /// Whether `ipv4` is one hop away by its address alone: loopback, link-local, or on a
    /// network this device is connected to.
    private func isDirectlyConnected(_ ipv4: String) -> Bool {
        guard let address = NetworkUtilities.ipv4ToUInt32(ipv4) else { return false }
        // 127.0.0.0/8 and 169.254.0.0/16 are never routed.
        if address >> 24 == 127 || address >> 16 == 0xA9FE {
            return true
        }
        return connectedNetworks().contains { $0.contains(ipAddress: ipv4) }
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
    private func performICMPTrace(
        socket: ICMPSocket,
        host: String,
        targetIP: String,
        maxHops: Int,
        timeout: TimeInterval,
        continuation: AsyncStream<TracerouteHop>.Continuation
    ) async {
        for ttl in 1...maxHops {
            guard isRunning else { break }

            var probeTimes: [Double] = []
            var hopIP: String?
            var destinationReached = false

            // Send multiple probes per hop
            for _ in 0..<probesPerHop {
                guard isRunning else { break }

                let response = await socket.sendProbe(
                    to: targetIP,
                    ttl: Int32(ttl),
                    timeout: timeout
                )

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
                hostname = await reverseDNS(ip)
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
    }

    // MARK: - HTTP Traceroute Fallback (check-host.net)

    /// Traces through check-host.net (see ``CheckHostTraceroute``).
    /// - Returns: `true` if at least one hop was yielded, `false` if the API failed
    ///   so the caller can fall back to a TCP probe.
    private func performHTTPTracerouteFallback(
        host: String,
        continuation: AsyncStream<TracerouteHop>.Continuation
    ) async -> Bool {
        guard let hops = await checkHost.hops(to: host, isRunning: { await self.isRunning }) else {
            return false
        }
        // The trace may have been stopped while the result was on its way.
        for hop in hops {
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
                let result = tcpProbe(host: targetIP, port: port, timeout: timeout, ttl: Int32(ttl))
                switch result {
                case .connected(let rtt), .refused(let rtt):
                    probeTimes.append(rtt)
                    destinationReached = true
                case .timeout, .error:
                    // Intermediate hop dropped packet (TTL expired) or no response — keep going
                    break
                }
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

    private enum ProbeResult {
        case connected(Double)   // RTT in milliseconds
        case refused(Double)     // Host responded with RST (still reachable)
        case timeout
        case error
    }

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
    ) -> ProbeResult {
        let startTime = ContinuousClock.now

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return .error }

        // Set IP TTL before connecting when performing traceroute probes
        if let ttlValue = ttl {
            var ttlOption = ttlValue
            setsockopt(fd, IPPROTO_IP, IP_TTL, &ttlOption, socklen_t(MemoryLayout<Int32>.size))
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
    private func reverseDNS(_ ipAddress: String) async -> String? {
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

// MARK: - Connected Networks

extension TracerouteService {
    /// The IPv4 network of every address on every interface that is up, VPN tunnels
    /// included, and the far end of each point-to-point link.
    static func connectedIPv4Networks() -> [NetworkUtilities.IPv4Network] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        func ipv4(_ address: UnsafeMutablePointer<sockaddr>?) -> UInt32? {
            guard let address, address.pointee.sa_family == UInt8(AF_INET) else { return nil }
            return UInt32(bigEndian: UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr)
        }
        func network(_ address: UInt32, _ mask: UInt32) -> NetworkUtilities.IPv4Network {
            NetworkUtilities.IPv4Network(
                networkAddress: address & mask, broadcastAddress: address & mask | ~mask, interfaceAddress: address, netmask: mask
            )
        }

        var networks: [NetworkUtilities.IPv4Network] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            let flags = Int32(interface.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let address = ipv4(interface.ifa_addr), let mask = ipv4(interface.ifa_netmask)
            else { continue }
            networks.append(network(address, mask))
            if flags & IFF_POINTOPOINT != 0, let peer = ipv4(interface.ifa_dstaddr) {
                networks.append(network(peer, .max))
            }
        }
        return networks
    }
}
