#if os(macOS)
import CoreWLAN
#endif
import Foundation

// MARK: - BSD routing table constants (not exported by iOS Swift SDK)
// Stable values from <net/route.h> across all Apple platforms.
private let kRTF_UP: Int32      = 0x1
private let kRTF_GATEWAY: Int32 = 0x2
private let kRTA_DST: Int32     = 0x1
private let kRTA_GATEWAY: Int32 = 0x2
private let kRTF_HOST: Int32    = 0x4
private let kRTF_REJECT: Int32 = 0x8, kRTF_BLACKHOLE: Int32 = 0x1000
private let kRTA_NETMASK: Int32 = 0x4
/// Every address bit a route message can carry (RTA_DST … RTA_BRD).
private let kRTA_KNOWN: Int32   = 0xFF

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
            return NetworkUtilities.isAddress(value, inNetwork: networkAddress, netmask: netmask)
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

    public typealias InterfaceIPv4 = (name: String, address: String)

    /// The IPv4 addresses of the interfaces that are up.
    public static func upInterfaceIPv4s() -> [InterfaceIPv4] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        return sequence(first: firstAddr, next: { $0.pointee.ifa_next }).compactMap { ptr in
            guard ptr.pointee.ifa_flags & UInt32(IFF_UP) != 0, let address = ptr.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { return nil }
            let value = UInt32(bigEndian: UnsafeRawPointer(address).load(as: sockaddr_in.self).sin_addr.s_addr)
            return (String(cString: ptr.pointee.ifa_name), uint32ToIPv4(value))
        }
    }

    /// Whether a wired, Wi-Fi or hotspot interface (en*, bridge*) has an address it was given.
    /// Cellular, VPN, self-assigned 169.254 and `isVirtualMachineBridge` addresses don't count (#777, #1228).
    public static func hasLocalNetwork(_ interfaces: [InterfaceIPv4]) -> Bool {
        interfaces.contains {
            ($0.name.hasPrefix("en") || $0.name.hasPrefix("bridge")) && !$0.address.hasPrefix("169.254.") && !isVirtualMachineBridge($0.name)
        }
    }

    /// A bridge macOS made for virtual machines or Internet Sharing, up without any network (#1228). It numbers
    /// those from 100, a user's own from 0. One with a router of its own is the Mac's network, whatever its number.
    /// An iPhone's hotspot is one too, and counts there (#777).
    public static func isVirtualMachineBridge(_ interface: String, router: (String) -> String? = detectRouter(ofInterface:)) -> Bool {
        #if os(macOS)
        return interface.hasPrefix("bridge") && Int(interface.dropFirst(6)) ?? 0 >= 100 && router(interface) == nil
        #else
        return false
        #endif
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
        if let gw = detectDefaultGatewayViaSysctl() {
            return gw
        }
        // Fallback: derive from subnet (works for most /24 home networks)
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
        detectDefaultGatewayViaSysctl()
    }

    /// The router of Wi-Fi's own default route, also while Ethernet or a VPN carries the traffic; nil when it has none.
    public static func detectWiFiRouter() -> String? {
        #if os(macOS)
        guard let wifi = CWWiFiClient.shared().interface()?.interfaceName else { return nil }
        #else
        let wifi = "en0"
        #endif
        return detectRouter(ofInterface: wifi)
    }

    /// The router of this interface's own default route; nil when it has none.
    public static func detectRouter(ofInterface name: String) -> String? {
        let index = if_nametoindex(name)
        return index == 0 ? nil : detectDefaultGatewayViaSysctl(interface: index)
    }

    /// Reads the BSD routing table via sysctl and returns the IPv4 default gateway, of one interface if given.
    private static func detectDefaultGatewayViaSysctl(interface: UInt32? = nil) -> String? {
        var mib: [Int32] = [CTL_NET, AF_ROUTE, 0, AF_INET, NET_RT_FLAGS, kRTF_GATEWAY]
        var bufLen = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &bufLen, nil, 0) == 0, bufLen > 0 else {
            return nil
        }
        var buf = [UInt8](repeating: 0, count: bufLen)
        guard sysctl(&mib, UInt32(mib.count), &buf, &bufLen, nil, 0) == 0 else { return nil }
        return defaultGateway(fromRoutingTable: Array(buf.prefix(bufLen)), interface: interface)
    }

    /// The gateway of the first default route in a routing-table dump, of one interface if given. Otherwise a VPN's
    /// or cellular's is taken only when no other interface has one: the router is on the LAN (#984).
    static func defaultGateway(
        fromRoutingTable buf: [UInt8], interface: UInt32? = nil, interfaceName: (UInt32) -> String? = interfaceName(at:)
    ) -> String? {
        let hdrSize = MemoryLayout<RouteMsgHdr>.size
        var offset = 0
        var fallback: String?

        while offset + hdrSize <= buf.count {
            guard let hdr = buf.withUnsafeBufferPointer({ ptr -> RouteMsgHdr? in
                guard let baseAddress = ptr.baseAddress else { return nil }
                return UnsafeRawPointer(baseAddress + offset).load(as: RouteMsgHdr.self)
            }) else {
                return nil
            }
            let msgLen = Int(hdr.rtm_msglen)
            guard msgLen > hdrSize, offset + msgLen <= buf.count else { break }
            defer { offset += msgLen }

            let result: String? = buf.withUnsafeBufferPointer { ptr in
                guard let baseAddress = ptr.baseAddress else { return nil }
                return defaultGateway(
                    fromRouteMessage: UnsafeRawPointer(baseAddress + offset), messageLength: msgLen, headerSize: hdrSize, interface: interface
                )
            }
            if let ip = result {
                let name = interfaceName(UInt32(hdr.rtm_index)) ?? "tun" // gone: passed over
                let flagged = hdr.rtm_flags & (kRTF_HOST | kRTF_REJECT | kRTF_BLACKHOLE) != 0 // one host's, or may drop
                guard interface == nil, flagged || ["utun", "ipsec", "ppp", "tun", "tap", "pdp_ip"].contains(where: name.hasPrefix) else { return ip }
                fallback = fallback ?? ip
            }
        }
        return fallback
    }

    static func interfaceName(at index: UInt32) -> String? {
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(index, &name) != nil else { return nil }
        return String(bytes: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    static func defaultGateway(fromRouteMessage base: UnsafeRawPointer, messageLength: Int, headerSize: Int, interface: UInt32? = nil) -> String? {
        let hdr = base.load(as: RouteMsgHdr.self)

        guard hdr.rtm_flags & kRTF_UP != 0,
              hdr.rtm_flags & kRTF_GATEWAY != 0,
              interface == nil || interface == UInt32(hdr.rtm_index),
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

        // A VPN's `0/1` also starts at 0.0.0.0, but its netmask has a bit set. The netmask's first byte is its
        // length, which can leave out zeros at the end; the address starts at byte 4.
        saOff += (max(Int(gateway.sin_len), MemoryLayout<sockaddr_in>.size) + 3) & ~3
        if hdr.rtm_addrs & kRTA_NETMASK != 0, saOff < messageLength {
            let mask = UnsafeRawBufferPointer(start: base + saOff, count: messageLength - saOff)
            if mask.prefix(min(Int(mask[0]), 8)).dropFirst(4).contains(where: { $0 != 0 }) { return nil }
        }

        return ipv4String(from: gateway.sin_addr)
    }

    // MARK: - Containment and scope

    /// Whether `address` is in the network `network`/`netmask`.
    static func isAddress(_ address: UInt32, inNetwork network: UInt32, netmask: UInt32) -> Bool {
        address & netmask == network & netmask
    }

    /// IPv4 blocks the IANA special-purpose registry marks not globally reachable, and
    /// multicast (224.0.0.0/4), which is no host's address. 192.88.99.2 is the one address of
    /// the deprecated 6to4 relay block that the registry gives a value for.
    private static let nonGlobalIPv4: [(network: UInt32, prefix: Int)] = [
        (0x0000_0000, 8), (0x0A00_0000, 8), (0x6440_0000, 10), (0x7F00_0000, 8), (0xA9FE_0000, 16), (0xAC10_0000, 12),
        (0xC000_0000, 24), (0xC000_0200, 24), (0xC058_6302, 32), (0xC0A8_0000, 16), (0xC612_0000, 15), (0xC633_6400, 24),
        (0xCB00_7100, 24), (0xE000_0000, 4), (0xF000_0000, 4)
    ]

    /// The two addresses in 192.0.0.0/24 the registry marks globally reachable (.9 and .10).
    private static let globalIPv4Exceptions: Set<UInt32> = [0xC000_0009, 0xC000_000A]

    static func isGlobalIPv4(_ address: UInt32) -> Bool {
        globalIPv4Exceptions.contains(address)
            || !nonGlobalIPv4.contains { isAddress(address, inNetwork: $0.network, netmask: UInt32.max << (32 - $0.prefix)) }
    }

    /// The 16 bytes of an IPv6 literal; nil when it isn't one. A zone (`%en0`) is not read.
    static func ipv6Bytes(_ address: String) -> [UInt8]? {
        var parsed = in6_addr()
        guard inet_pton(AF_INET6, address, &parsed) == 1 else { return nil }
        return withUnsafeBytes(of: &parsed) { Array($0) }
    }

    /// Whether the IPv6 address `bytes` is in `prefix`/`length`.
    static func isAddress(_ bytes: [UInt8], inPrefix prefix: [UInt8], length: Int) -> Bool {
        let whole = length / 8
        let rest = length % 8
        guard bytes.count == 16, prefix.count == 16, (0 ... 128).contains(length), bytes.prefix(whole).elementsEqual(prefix.prefix(whole)) else {
            return false
        }
        guard rest > 0 else { return true }
        let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - rest))
        return bytes[whole] & mask == prefix[whole] & mask
    }

    private static func ipv6Blocks(_ blocks: [(String, Int)]) -> [(prefix: [UInt8], length: Int)] {
        blocks.compactMap { block in ipv6Bytes(block.0).map { ($0, block.1) } }
    }

    /// The IPv4 address inside an address of the well-known NAT64 prefix, 64:ff9b::/96.
    static func nat64IPv4(_ bytes: [UInt8]) -> UInt32? {
        guard isAddress(bytes, inPrefix: [0, 0x64, 0xFF, 0x9B] + [UInt8](repeating: 0, count: 12), length: 96) else { return nil }
        return bytes[12...].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    /// IPv6 space that holds global unicast addresses: 2000::/3.
    private static let globalIPv6 = ipv6Blocks([("2000::", 3)])
    /// Blocks inside it that the registry marks not globally reachable, or gives no answer
    /// for (Teredo inside 2001::/23, and 6to4, which can carry a private IPv4 address).
    private static let nonGlobalIPv6 = ipv6Blocks([("2001::", 23), ("2001:db8::", 32), ("2002::", 16), ("3fff::", 20)])
    /// Allocations inside 2001::/23 that the registry marks globally reachable.
    private static let globalIPv6Exceptions = ipv6Blocks([
        ("2001:1::1", 128), ("2001:1::2", 128), ("2001:1::3", 128), ("2001:3::", 32), ("2001:4:112::", 48), ("2001:20::", 28), ("2001:30::", 28)
    ])

    /// Whether `address` is globally reachable by the IANA special-purpose registries
    /// (IPv4 as of 2026-12-08, IPv6 as of 2025-10-09): it means the same host from anywhere
    /// on the internet. Nil when it isn't an IPv4 or IPv6 literal (a hostname, say).
    ///
    /// An IPv4-mapped IPv6 address is not global (the registry says so), nor is a scoped
    /// one (`%en0`). This says nothing of whether the address is on one of this device's own
    /// networks: see ``LocalNetworks``.
    public static func isGlobalAddress(_ address: String) -> Bool? {
        if let ipv4 = ipv4ToUInt32(address) {
            return isGlobalIPv4(ipv4)
        }
        guard !address.contains("%") else { return address.contains(":") ? false : nil }
        guard let bytes = ipv6Bytes(address) else { return nil }
        // The well-known NAT64 prefix stands for an IPv4 address, and is global only when
        // that address is (RFC 6052 §3.1).
        if let embedded = nat64IPv4(bytes) {
            return isGlobalIPv4(embedded)
        }
        func isIn(_ blocks: [(prefix: [UInt8], length: Int)]) -> Bool {
            blocks.contains { isAddress(bytes, inPrefix: $0.prefix, length: $0.length) }
        }
        return isIn(globalIPv6Exceptions) || (isIn(globalIPv6) && !isIn(nonGlobalIPv6))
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

extension NetworkUtilities {
    // MARK: - Link evidence

    /// One IPv4 address of an interface that is up.
    struct InterfaceAddress: Sendable, Equatable {
        var address: UInt32
        var netmask: UInt32
        /// The far end of a point-to-point link.
        var peer: UInt32?
        var isPointToPoint = false
    }

    /// An IPv4 route, through a gateway unless it is one of ``LinkEvidence/connectedRoutes``.
    struct GatewayRoute: Sendable, Equatable {
        var destination: UInt32
        var netmask: UInt32
    }

    /// How near a target is, as far as this device can show.
    enum LinkStanding: Sendable, Equatable {
        /// Proven to be on a link this device is on: one hop away.
        case onLink
        /// Inside one of this device's networks, or nothing is known about them, with no proof
        /// it is one hop away. A trace's first echo from it proves nothing, and it is not
        /// shown to anyone else.
        case possiblyLocal
        /// On none of this device's networks.
        case elsewhere
    }

    /// What this device knows about how it would reach a target, and what that proves.
    ///
    /// A target is on a link this device is on, one hop away, only when all of this holds:
    /// - the kernel sends to it from an interface's own address (the route it selected uses
    ///   that interface);
    /// - exactly one interface has that address (two that share it can't be told apart);
    /// - the target is in that interface's subnet or, for a point-to-point interface, is one
    ///   of the link's two ends. A tunnel's netmask and routes say what is sent into it, not
    ///   what is at its far end;
    /// - the routing table can be read, and no route through a gateway that is at least as
    ///   specific as the link's own route covers the target. A table with no such route at
    ///   all proves a network with no router only when it lists the link's own route: a
    ///   sandbox can hide the table, which then looks empty.
    ///
    /// Loopback needs none of it. Without that proof a target inside any interface's network
    /// (or any target, when no interface can be listed) may still be local.
    struct LinkEvidence: Sendable {
        var interfaces: [InterfaceAddress]
        /// The address the kernel sends from to reach the target; nil when it couldn't be learned.
        var source: UInt32?
        /// The routes that go through a gateway; nil when the routing table couldn't be read.
        /// None at all counts only beside the link's own route in ``connectedRoutes``.
        var gatewayRoutes: [GatewayRoute]?
        /// The routes to networks and hosts on this device's own links, which go through no
        /// gateway. Read only when no gateway route is listed.
        var connectedRoutes: [GatewayRoute] = []
        /// An interface's network couldn't be read, so `interfaces` doesn't show what is
        /// outside them: nothing is proven on-link, and nothing is elsewhere.
        var isInventoryIncomplete = false
        /// This device's own addresses on loopback interfaces: never elsewhere, and (but
        /// for 127.0.0.0/8) not proven one hop away either.
        var ownAddresses: [UInt32] = []

        func isOnLink(_ ipv4: String) -> Bool {
            standing(of: ipv4) == .onLink
        }

        func standing(of ipv4: String) -> LinkStanding {
            guard let target = ipv4ToUInt32(ipv4) else { return .possiblyLocal }
            // 127.0.0.0/8 never leaves the device.
            if isAddress(target, inNetwork: 0x7F00_0000, netmask: 0xFF00_0000) || isProvenOnLink(target) {
                return .onLink
            }
            let isHeld = ownAddresses.contains(target) || LocalNetworks(ipv4: interfaces).holds(target)
            return interfaces.isEmpty || isInventoryIncomplete || isHeld ? .possiblyLocal : .elsewhere
        }

        private func isProvenOnLink(_ target: UInt32) -> Bool {
            guard !isInventoryIncomplete, let source, let gatewayRoutes else { return false }
            let sending = interfaces.filter { $0.address == source }
            guard let interface = sending.first, sending.count == 1 else { return false }
            let linkMask: UInt32
            if interface.isPointToPoint {
                guard target == interface.address || target == interface.peer else { return false }
                linkMask = .max
            } else {
                guard isAddress(target, inNetwork: interface.address, netmask: interface.netmask) else { return false }
                linkMask = interface.netmask
            }
            let linkRoute = GatewayRoute(destination: interface.address & linkMask, netmask: linkMask)
            guard !gatewayRoutes.isEmpty || connectedRoutes.contains(linkRoute) else { return false }
            return !gatewayRoutes.contains { route in
                route.netmask.nonzeroBitCount >= linkMask.nonzeroBitCount
                    && isAddress(target, inNetwork: route.destination, netmask: route.netmask)
            }
        }

        /// The standing this device can show now for `ipv4`.
        static func standing(of ipv4: String) -> LinkStanding {
            let networks = LocalNetworks.current()
            let gateways = NetworkUtilities.gatewayRoutes()
            let connected = gateways == nil ? NetworkUtilities.connectedRoutes() : nil
            return LinkEvidence(
                interfaces: networks.ipv4, source: selectedSource(for: ipv4),
                gatewayRoutes: gateways ?? connected.map { _ in [] }, connectedRoutes: connected ?? [],
                isInventoryIncomplete: networks.isIPv4Incomplete, ownAddresses: networks.ownIPv4
            ).standing(of: ipv4)
        }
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

    // MARK: - Gateway routes

    /// The size of a routing-table message's header.
    static let routeMessageHeaderSize = MemoryLayout<RouteMsgHdr>.size

    /// Every active IPv4 route through a gateway, from the routing table. Nil when the table
    /// can't be read, is empty, or holds an entry that can't be read in full: a missing
    /// route must not pass for a route that isn't there.
    static func gatewayRoutes() -> [GatewayRoute]? {
        routingTable(NET_RT_FLAGS, flags: kRTF_GATEWAY).flatMap(parseGatewayRoutes)
    }

    /// Every active IPv4 route that goes through no gateway, read from the whole table. Nil
    /// when that can't be read, is empty, or does list a route through a gateway.
    static func connectedRoutes() -> [GatewayRoute]? {
        routingTable(NET_RT_DUMP, flags: 0).flatMap(parseConnectedRoutes)
    }

    /// A dump of the IPv4 routing table: a run of route messages. Nil when it can't be read
    /// or is empty.
    private static func routingTable(_ operation: Int32, flags: Int32) -> [UInt8]? {
        var mib: [Int32] = [CTL_NET, AF_ROUTE, 0, AF_INET, operation, flags]
        // The table can grow between asking its size and reading it, so leave room and try again.
        for _ in 0 ..< 3 {
            var needed = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &needed, nil, 0) == 0, needed > 0 else { return nil }
            var length = needed + 16 * routeMessageHeaderSize
            var buffer = [UInt8](repeating: 0, count: length)
            if sysctl(&mib, UInt32(mib.count), &buffer, &length, nil, 0) == 0 {
                return Array(buffer.prefix(length))
            }
            guard errno == ENOMEM else { return nil }
        }
        return nil
    }

    /// Reads the active gateway routes out of a routing-table dump; nil when it has none or
    /// any of it is malformed.
    static func parseGatewayRoutes(_ buffer: [UInt8]) -> [GatewayRoute]? {
        guard let active = activeRoutes(buffer) else { return nil }
        let entries = active.filter { $0.header.rtm_flags & kRTF_GATEWAY != 0 }
        let routes = entries.compactMap { gatewayRoute(header: $0.header, addresses: $0.addresses) }
        return routes.isEmpty || routes.count < entries.count ? nil : routes
    }

    /// The active routes in a routing-table dump, each its header and the socket addresses
    /// that follow it; nil when a message is cut off.
    private static func activeRoutes(_ buffer: [UInt8]) -> [(header: RouteMsgHdr, addresses: ArraySlice<UInt8>)]? {
        let headerSize = MemoryLayout<RouteMsgHdr>.size
        var routes: [(header: RouteMsgHdr, addresses: ArraySlice<UInt8>)] = []
        var offset = 0
        while offset < buffer.count {
            guard offset + headerSize <= buffer.count else { return nil }
            let header = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: RouteMsgHdr.self) }
            let end = offset + Int(header.rtm_msglen)
            guard Int(header.rtm_msglen) >= headerSize, end <= buffer.count else { return nil }
            if header.rtm_flags & kRTF_UP != 0 {
                routes.append((header, buffer[(offset + headerSize) ..< end]))
            }
            offset = end
        }
        return routes
    }

    /// Reads the active routes that go through no gateway out of a whole routing-table dump;
    /// nil when it has none, is cut off, or has a route through a gateway. An entry that can't
    /// be read is left out: a route that is missing here only leaves a link unproven.
    static func parseConnectedRoutes(_ buffer: [UInt8]) -> [GatewayRoute]? {
        guard let active = activeRoutes(buffer), active.allSatisfy({ $0.header.rtm_flags & kRTF_GATEWAY == 0 }) else { return nil }
        let routes = active.compactMap { gatewayRoute(header: $0.header, addresses: $0.addresses) }
        return routes.isEmpty ? nil : routes
    }

    /// What a socket address in a route message is there for, which fixes the shapes it may have.
    private enum RouteField {
        case destination, gateway, netmask, other

        /// Whether a field may be this socket address (its declared length, unpadded).
        func allows(_ socketAddress: ArraySlice<UInt8>) -> Bool {
            let length = socketAddress.count
            let family = length >= 2 ? Int32(socketAddress[socketAddress.startIndex + 1]) : AF_UNSPEC
            switch self {
            case .destination:
                // A whole IPv4 address.
                return family == AF_INET && length == MemoryLayout<sockaddr_in>.size
            case .gateway:
                // An IPv4 or IPv6 router, each whole; or a link-layer address that holds the
                // name, address and selector it says it has (bytes 5-7, data from byte 8).
                switch family {
                case AF_INET: return length == MemoryLayout<sockaddr_in>.size
                case AF_INET6: return length == MemoryLayout<sockaddr_in6>.size
                case AF_LINK:
                    guard length >= 8 else { return false }
                    let parts = socketAddress[(socketAddress.startIndex + 5) ..< (socketAddress.startIndex + 8)].reduce(0) { $0 + Int($1) }
                    return length >= 8 + parts
                default: return false
                }
            case .netmask:
                // Empty (the default route), or cut short after its last set byte, or whole.
                // Darwin leaves the family of a netmask unset.
                return length == 0 || (5 ... MemoryLayout<sockaddr_in>.size).contains(length)
            case .other:
                return true
            }
        }
    }

    /// One route from the socket addresses that follow its header: one for each bit
    /// of `rtm_addrs`, in bit order (destination, gateway, netmask, then the rest), each
    /// padded to four bytes. Nil when one is missing, has a shape its kind can't have or
    /// runs past the message; when the netmask has a gap; or when the addresses the header
    /// lists don't account for every byte of the message. A field read short would
    /// otherwise leave the real netmask unread.
    private static func gatewayRoute(header: RouteMsgHdr, addresses: ArraySlice<UInt8>) -> GatewayRoute? {
        var position = addresses.startIndex
        // A zero-length socket address (the default route's netmask) takes four bytes.
        func next(_ field: RouteField) -> ArraySlice<UInt8>? {
            guard position < addresses.endIndex else { return nil }
            let length = Int(addresses[position])
            let padded = max(4, (length + 3) & ~3)
            guard position + padded <= addresses.endIndex else { return nil }
            let socketAddress = addresses[position ..< position + length]
            guard field.allows(socketAddress) else { return nil }
            // A netmask is cut short after its last set byte, so nothing set may follow it
            // in its padding: a length that hides a set byte would make the route look wider.
            if field == .netmask, !addresses[(position + length) ..< (position + padded)].allSatisfy({ $0 == 0 }) {
                return nil
            }
            position += padded
            return socketAddress
        }
        // Bytes 4-7 of a sockaddr_in are the address; a short netmask's missing bytes are zero.
        func address(_ socketAddress: ArraySlice<UInt8>) -> UInt32 {
            (4 ..< 8).reduce(UInt32(0)) { value, index in
                value << 8 | UInt32(index < socketAddress.count ? socketAddress[socketAddress.startIndex + index] : 0)
            }
        }
        guard header.rtm_addrs & kRTA_DST != 0, header.rtm_addrs & ~kRTA_KNOWN == 0, let destination = next(.destination) else { return nil }
        if header.rtm_addrs & kRTA_GATEWAY != 0 {
            guard next(.gateway) != nil else { return nil }
        }
        var netmask: UInt32?
        if header.rtm_addrs & kRTA_NETMASK != 0 {
            guard let mask = next(.netmask) else { return nil }
            netmask = address(mask)
        }
        // Whatever else the header lists (genmask, interface, broadcast, …) is stepped over.
        var bit = kRTA_NETMASK << 1
        while bit & kRTA_KNOWN != 0 {
            if header.rtm_addrs & bit != 0 {
                guard next(.other) != nil else { return nil }
            }
            bit <<= 1
        }
        guard position == addresses.endIndex else { return nil }
        guard header.rtm_flags & kRTF_HOST == 0 else {
            return GatewayRoute(destination: address(destination), netmask: .max)
        }
        // A netmask is ones then zeros.
        guard let netmask, ~netmask & (~netmask &+ 1) == 0 else { return nil }
        return GatewayRoute(destination: address(destination) & netmask, netmask: netmask)
    }
}
