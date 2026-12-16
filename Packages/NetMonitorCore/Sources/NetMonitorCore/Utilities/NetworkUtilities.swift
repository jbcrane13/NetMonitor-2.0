import Foundation

// MARK: - BSD routing table constants (not exported by iOS Swift SDK)
// Stable values from <net/route.h> across all Apple platforms.
private let kRTF_UP: Int32      = 0x1
private let kRTF_GATEWAY: Int32 = 0x2
private let kRTA_DST: Int32     = 0x1
private let kRTA_GATEWAY: Int32 = 0x2
private let kRTA_NETMASK: Int32 = 0x4
private let kRTF_HOST: Int32    = 0x4
private let kRTF_IFSCOPE: Int32 = 0x1000000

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

    /// The IPv4 default gateway from the routing table only; nil when the lookup fails or the
    /// table names none it can be sure of, never a guess from the subnet. For checks that must
    /// fail closed (#585: is the Mac on this network). nil is not evidence that there is no
    /// default route: a system may show a sandboxed app only part of the table.
    public static func detectRoutedGateway() -> String? {
        routingTable([CTL_NET, AF_ROUTE, 0, AF_INET, NET_RT_FLAGS, kRTF_GATEWAY]).flatMap(routedGateway(inGatewayRoutes:))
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

    /// The gateway of the one IPv4 default route these messages name: destination 0.0.0.0 with
    /// an all-zero netmask, not a host route, not scoped to one interface. nil when there is
    /// none, when two disagree, or when any message does not add up.
    static func routedGateway(inGatewayRoutes buf: [UInt8]) -> String? {
        let hdrSize = MemoryLayout<RouteMsgHdr>.size
        var gateways: Set<String> = []
        var offset = 0

        while offset < buf.count {
            guard offset + hdrSize <= buf.count else { return nil }
            let hdr = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: RouteMsgHdr.self) }
            let msgLen = Int(hdr.rtm_msglen)
            guard msgLen > hdrSize, offset + msgLen <= buf.count else { return nil }
            let addresses = buf[(offset + hdrSize)..<(offset + msgLen)]
            offset += msgLen

            switch defaultRoute(flags: hdr.rtm_flags, present: hdr.rtm_addrs, addresses: addresses) {
            case .notDefault: continue
            case .untrusted: return nil
            case let .gateway(address): gateways.insert(address)
            }
        }
        return gateways.count == 1 ? gateways.first : nil
    }

    private enum RouteReading {
        case notDefault
        /// It looks like a default route and something about it cannot be read.
        case untrusted
        case gateway(String)
    }

    /// Reads one message's addresses: destination, gateway, then netmask, each as long as its
    /// own first byte says (rounded up to four bytes; a zero length takes four).
    private static func defaultRoute(flags: Int32, present: Int32, addresses: ArraySlice<UInt8>) -> RouteReading {
        guard flags & kRTF_UP != 0, flags & kRTF_GATEWAY != 0,
              present & kRTA_DST != 0, present & kRTA_GATEWAY != 0 else { return .notDefault }

        var rest = addresses
        func next() -> ArraySlice<UInt8>? {
            guard let length = rest.first.map(Int.init) else { return nil }
            let padded = length == 0 ? 4 : (length + 3) & ~3
            guard padded <= rest.count else { return nil }
            defer { rest = rest.dropFirst(padded) }
            return rest.prefix(length)
        }
        func ipv4(_ address: ArraySlice<UInt8>) -> [UInt8]? {
            guard address.count >= 8, address[address.startIndex + 1] == UInt8(AF_INET) else { return nil }
            return Array(address.dropFirst(4).prefix(4))
        }

        guard let destination = next() else { return .untrusted }
        guard ipv4(destination) == [0, 0, 0, 0], flags & kRTF_HOST == 0, flags & kRTF_IFSCOPE == 0 else { return .notDefault }
        // Without its netmask, 0.0.0.0/0 cannot be told from a narrower route such as 0.0.0.0/1.
        guard let gateway = next(), present & kRTA_NETMASK != 0, let netmask = next() else { return .untrusted }
        guard netmask.dropFirst(4).allSatisfy({ $0 == 0 }) else { return .notDefault }
        guard let octets = ipv4(gateway), octets != [0, 0, 0, 0] else { return .untrusted }
        return .gateway(octets.map(String.init).joined(separator: "."))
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
