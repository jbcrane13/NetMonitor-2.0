import Foundation

// MARK: - BSD routing table constants (not exported by iOS Swift SDK)
// Stable values from <net/route.h> across all Apple platforms.
private let kRTF_UP: Int32      = 0x1
private let kRTF_GATEWAY: Int32 = 0x2
private let kRTA_DST: Int32     = 0x1
private let kRTA_GATEWAY: Int32 = 0x2

private struct RouteMetrics {
    var rmx_locks: UInt32
    var rmx_mtu: UInt32
    var rmx_hopcount: UInt32
    var rmx_expire: Int32
    var rmx_recvpipe: UInt32
    var rmx_sendpipe: UInt32
    var rmx_ssthresh: UInt32
    var rmx_rtt: UInt32
    var rmx_rttvar: UInt32
    var rmx_pksent: UInt32
    var rmx_state: UInt32
    var rmx_filler: (UInt32, UInt32, UInt32)
}

private struct RouteMsgHdr {
    var rtm_msglen: UInt16
    var rtm_version: UInt8
    var rtm_type: UInt8
    var rtm_index: UInt16
    var rtm_flags: Int32
    var rtm_addrs: Int32
    var rtm_pid: Int32
    var rtm_seq: Int32
    var rtm_errno: Int32
    var rtm_use: Int32
    var rtm_inits: UInt32
    var rtm_rmx: RouteMetrics
}

// MARK: - NetworkUtilities

/// Shared network interface utilities for detecting local IP addresses and subnets.
public enum NetworkUtilities {

    // MARK: - IPv4Network

    public struct IPv4Network: Codable, Sendable, Equatable, Hashable {
        public let networkAddress: UInt32
        public let broadcastAddress: UInt32
        public let interfaceAddress: UInt32
        public let netmask: UInt32

        public init(networkAddress: UInt32, broadcastAddress: UInt32, interfaceAddress: UInt32, netmask: UInt32) {
            self.networkAddress = networkAddress
            self.broadcastAddress = broadcastAddress
            self.interfaceAddress = interfaceAddress
            self.netmask = netmask
        }

        public var prefixLength: Int { netmask.nonzeroBitCount }

        /// Returns whether the given IPv4 address belongs to this network.
        public func contains(ipAddress: String) -> Bool {
            guard let value = NetworkUtilities.ipv4ToUInt32(ipAddress) else { return false }
            return (value & netmask) == networkAddress
        }

        /// Generates host addresses within the network.
        /// For very large subnets, returns a bounded window centered on the interface IP.
        public func hostAddresses(limit: Int, excludingInterface: Bool = true) -> [String] {
            guard limit > 0, networkAddress < broadcastAddress, broadcastAddress - networkAddress > 1 else { return [] }

            let firstHost = networkAddress &+ 1
            let lastHost = broadcastAddress &- 1
            let totalHosts = Int(UInt64(lastHost) - UInt64(firstHost) + 1)
            let targetCount = min(limit, totalHosts)

            let localHost = min(max(interfaceAddress, firstHost), lastHost)
            var rangeStart = firstHost
            var rangeEnd = lastHost

            if totalHosts > targetCount {
                let halfWindow = UInt32(targetCount / 2)
                rangeStart = localHost > firstHost &+ halfWindow ? localHost &- halfWindow : firstHost
                let maxStart = lastHost &- UInt32(targetCount - 1)
                if rangeStart > maxStart {
                    rangeStart = maxStart
                }
                rangeEnd = rangeStart &+ UInt32(targetCount - 1)
            }

            var addresses: [String] = []
            addresses.reserveCapacity(targetCount)

            func appendRange(from start: UInt32, to end: UInt32) {
                guard start <= end else { return }
                var current = start
                while current <= end, addresses.count < targetCount {
                    if !(excludingInterface && current == interfaceAddress) {
                        addresses.append(NetworkUtilities.uint32ToIPv4(current))
                    }
                    if current == UInt32.max {
                        break
                    }
                    current &+= 1
                }
            }

            appendRange(from: rangeStart, to: rangeEnd)
            if addresses.count < targetCount, rangeStart > firstHost {
                appendRange(from: firstHost, to: rangeStart &- 1)
            }
            if addresses.count < targetCount, rangeEnd < lastHost {
                appendRange(from: rangeEnd &+ 1, to: lastHost)
            }

            return addresses
        }
    }

    // MARK: - Interface Detection

    /// Detects the local IP address for a given network interface.
    /// - Parameter interface: The interface name (default: "en0" for primary WiFi)
    /// - Returns: The IP address string, or nil if not found
    public static func detectLocalIPAddress(interface: String = "en0") -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let iface = ptr.pointee
            guard iface.ifa_addr.pointee.sa_family == UInt8(AF_INET), String(cString: iface.ifa_name) == interface else { continue }

            var addr = iface.ifa_addr.pointee
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(&addr, socklen_t(iface.ifa_addr.pointee.sa_len),
                        &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
            let length = strnlen(hostname, hostname.count)
            let bytes = hostname.prefix(length).map { UInt8(bitPattern: $0) }
            return String(bytes: bytes, encoding: .utf8)
        }
        return nil
    }

    /// Detects the full IPv4 network descriptor for a given interface.
    /// - Parameter interface: The interface name (default: "en0")
    /// - Returns: An `IPv4Network`, or nil if unavailable.
    public static func detectLocalIPv4Network(interface: String = "en0") -> IPv4Network? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let iface = ptr.pointee
            guard iface.ifa_addr.pointee.sa_family == UInt8(AF_INET), String(cString: iface.ifa_name) == interface,
                  let addrPtr = iface.ifa_addr, let netmaskPtr = iface.ifa_netmask else { continue }

            let address = UnsafeRawPointer(addrPtr).assumingMemoryBound(to: sockaddr_in.self).pointee
            let mask = UnsafeRawPointer(netmaskPtr).assumingMemoryBound(to: sockaddr_in.self).pointee

            let interfaceAddress = UInt32(bigEndian: address.sin_addr.s_addr)
            let netmask = UInt32(bigEndian: mask.sin_addr.s_addr)
            let networkAddress = interfaceAddress & netmask
            let broadcastAddress = networkAddress | ~netmask

            return IPv4Network(
                networkAddress: networkAddress,
                broadcastAddress: broadcastAddress,
                interfaceAddress: interfaceAddress,
                netmask: netmask
            )
        }
        return nil
    }

    /// Detects the subnet prefix string (e.g., "192.168.1") for a given interface.
    public static func detectSubnet(interface: String = "en0") -> String? {
        guard let ip = detectLocalIPAddress(interface: interface) else { return nil }
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return nil }
        return "\(parts[0]).\(parts[1]).\(parts[2])"
    }

    /// What the routing table says about the IPv4 default route (#722).
    public enum DefaultRouteLookup: Sendable, Equatable {
        /// A default route through this gateway.
        case gateway(String)
        /// The table was read and shows routes, none of them a default route.
        case noDefaultRoute
        /// The table could not be read, or showed this app nothing at all: no evidence either way.
        case unavailable
    }

    /// Detects the default gateway IP by reading the BSD routing table via sysctl.
    /// Falls back to a subnet heuristic if the routing table query fails.
    public static func detectDefaultGateway(interface: String = "en0") -> String? {
        detectRoutedGateway() ?? guessGatewayFromSubnet(interface: interface)
    }

    /// The subnet's first host, which is the router on most home networks. A guess: it reads no
    /// routing table and proves nothing about a gateway.
    public static func guessGatewayFromSubnet(interface: String = "en0") -> String? {
        if let network = detectLocalIPv4Network(interface: interface),
           network.broadcastAddress > network.networkAddress {
            return uint32ToIPv4(network.networkAddress &+ 1)
        }
        guard let subnet = detectSubnet(interface: interface) else { return nil }
        return "\(subnet).1"
    }

    /// The IPv4 default gateway from the routing table only; nil when the lookup fails, never a
    /// guess from the subnet. For checks that must fail closed (#585: is the Mac on this network).
    public static func detectRoutedGateway() -> String? {
        if case let .gateway(address) = lookUpDefaultRoute() {
            return address
        }
        return nil
    }

    /// One read of the routing table, saying which of the three it found. An empty answer counts
    /// as no default route only if the table shows this app any route at all: a system may hide
    /// entries from a sandboxed app while the call succeeds (macOS 27 does so for ARP entries).
    public static func lookUpDefaultRoute() -> DefaultRouteLookup {
        classifyDefaultRoute(
            gatewayRoutes: routingTable([CTL_NET, AF_ROUTE, 0, AF_INET, NET_RT_FLAGS, kRTF_GATEWAY]),
            showsAnyRoute: { routingTable([CTL_NET, AF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0])?.isEmpty == false }
        )
    }

    /// `gatewayRoutes` is the table's gateway routes as the system returned them; nil when the
    /// read failed.
    static func classifyDefaultRoute(gatewayRoutes: [UInt8]?, showsAnyRoute: () -> Bool) -> DefaultRouteLookup {
        guard let gatewayRoutes else { return .unavailable }
        let found = defaultRoute(inGatewayRoutes: gatewayRoutes)
        if found == .noDefaultRoute, !showsAnyRoute() {
            return .unavailable
        }
        return found
    }

    /// Reads routing-table messages via sysctl; nil when the call fails, empty when it returns none.
    static func routingTable(_ query: [Int32]) -> [UInt8]? {
        var mib = query
        var bufLen = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &bufLen, nil, 0) == 0 else { return nil }
        guard bufLen > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: bufLen)
        guard sysctl(&mib, UInt32(mib.count), &buf, &bufLen, nil, 0) == 0 else { return nil }
        return Array(buf.prefix(bufLen))
    }

    /// The IPv4 default gateway named by these gateway-route messages; nil when they name none
    /// or cannot be trusted.
    static func routedGateway(inGatewayRoutes buf: [UInt8]) -> String? {
        if case let .gateway(address) = defaultRoute(inGatewayRoutes: buf) {
            return address
        }
        return nil
    }

    /// Walks the messages for the IPv4 default route. Messages that do not add up are no evidence.
    private static func defaultRoute(inGatewayRoutes buf: [UInt8]) -> DefaultRouteLookup {
        let bufLen = buf.count
        let hdrSize = MemoryLayout<RouteMsgHdr>.size
        var offset = 0

        while offset + hdrSize <= bufLen {
            let length = buf.withUnsafeBufferPointer { ptr -> Int? in
                guard let baseAddress = ptr.baseAddress else { return nil }
                return Int(UnsafeRawPointer(baseAddress + offset).load(as: RouteMsgHdr.self).rtm_msglen)
            }
            guard let msgLen = length, msgLen > hdrSize, offset + msgLen <= bufLen else { return .unavailable }
            defer { offset += msgLen }

            let result: String? = buf.withUnsafeBufferPointer { ptr in
                guard let baseAddress = ptr.baseAddress else { return nil }
                return defaultGateway(fromRouteMessage: UnsafeRawPointer(baseAddress + offset), messageLength: msgLen, headerSize: hdrSize)
            }
            if let ip = result {
                return .gateway(ip)
            }
        }
        return offset == bufLen ? .noDefaultRoute : .unavailable
    }

    private static func defaultGateway(fromRouteMessage base: UnsafeRawPointer, messageLength: Int, headerSize: Int) -> String? {
        let hdr = base.load(as: RouteMsgHdr.self)

        guard hdr.rtm_flags & kRTF_UP != 0,
              hdr.rtm_flags & kRTF_GATEWAY != 0,
              hdr.rtm_addrs & kRTA_DST != 0,
              hdr.rtm_addrs & kRTA_GATEWAY != 0 else { return nil }

        var saOff = headerSize
        guard saOff + MemoryLayout<sockaddr_in>.size <= messageLength else { return nil }
        let dst = (base + saOff).load(as: sockaddr_in.self)
        guard dst.sin_family == sa_family_t(AF_INET), dst.sin_addr.s_addr == 0 else { return nil }

        let dstLen = max(Int(dst.sin_len), MemoryLayout<sockaddr_in>.size)
        saOff += (dstLen + 3) & ~3

        guard saOff + MemoryLayout<sockaddr_in>.size <= messageLength else { return nil }
        let gateway = (base + saOff).load(as: sockaddr_in.self)
        guard gateway.sin_family == sa_family_t(AF_INET) else { return nil }

        return ipv4String(from: gateway.sin_addr)
    }

    private static func ipv4String(from address: in_addr) -> String? {
        var addr = address
        var str = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &str, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        let bytes = str.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        guard let ip = String(bytes: bytes, encoding: .utf8) else { return nil }
        return ip.isEmpty || ip == "0.0.0.0" ? nil : ip
    }

    // MARK: - Helpers

    public static func ipv4ToUInt32(_ address: String) -> UInt32? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let octet = UInt8(part) else { return nil }
            value = (value << 8) | UInt32(octet)
        }
        return value
    }

    public static func uint32ToIPv4(_ value: UInt32) -> String {
        "\((value >> 24) & 0xFF).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
    }
}
