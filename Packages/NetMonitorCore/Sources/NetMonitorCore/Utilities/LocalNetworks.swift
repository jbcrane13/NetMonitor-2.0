import Foundation

extension NetworkUtilities {
    /// One IPv6 network of an interface that is up.
    struct IPv6Network: Sendable, Equatable {
        var address: [UInt8]
        var prefixLength: Int
        /// The far end of a point-to-point link.
        var peer: [UInt8]?
    }

    /// One address of an interface that is up, as the system lists it: bytes in network order.
    struct InterfaceRecord: Sendable, Equatable {
        /// `AF_INET` or `AF_INET6`.
        var family: Int32
        var address: [UInt8]
        /// Nil when the system gave none.
        var netmask: [UInt8]?
        /// The far end of a point-to-point link.
        var peer: [UInt8]?
        var isPointToPoint = false
    }

    /// The networks this device is on. An address inside one of them names something local
    /// whatever range it is numbered from, so it is nobody else's business.
    struct LocalNetworks: Sendable, Equatable {
        var ipv4: [InterfaceAddress]
        var ipv6: [IPv6Network] = []
        /// An IPv4 interface's network couldn't be read, so the list doesn't show what is
        /// outside it: no IPv4 address can be called remote.
        var isIPv4Incomplete = false
        /// The same for IPv6.
        var isIPv6Incomplete = false

        init(ipv4: [InterfaceAddress], ipv6: [IPv6Network] = [], isIPv4Incomplete: Bool = false, isIPv6Incomplete: Bool = false) {
            self.ipv4 = ipv4
            self.ipv6 = ipv6
            self.isIPv4Incomplete = isIPv4Incomplete
            self.isIPv6Incomplete = isIPv6Incomplete
        }

        /// The networks of `records`. A record whose netmask is missing or malformed keeps
        /// its address and its far end, as a network of that one address, and marks its
        /// family incomplete.
        init(records: [InterfaceRecord]) {
            self.init(ipv4: [])
            func ipv4Value(_ bytes: [UInt8]?) -> UInt32? {
                bytes.flatMap { $0.count == 4 ? $0.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } : nil }
            }
            for record in records {
                switch record.family {
                case AF_INET:
                    guard let address = ipv4Value(record.address) else {
                        isIPv4Incomplete = true
                        continue
                    }
                    let netmask = ipv4Value(record.netmask)
                    isIPv4Incomplete = isIPv4Incomplete || netmask == nil
                    ipv4.append(InterfaceAddress(
                        address: address, netmask: netmask ?? .max,
                        peer: record.isPointToPoint ? ipv4Value(record.peer) : nil, isPointToPoint: record.isPointToPoint
                    ))
                case AF_INET6:
                    guard record.address.count == 16 else {
                        isIPv6Incomplete = true
                        continue
                    }
                    let prefixLength = record.netmask.flatMap(Self.prefixLength(ofNetmask:))
                    isIPv6Incomplete = isIPv6Incomplete || prefixLength == nil
                    ipv6.append(IPv6Network(
                        address: record.address, prefixLength: prefixLength ?? 128,
                        peer: record.isPointToPoint ? record.peer.flatMap { $0.count == 16 ? $0 : nil } : nil
                    ))
                default:
                    continue
                }
            }
        }

        /// The prefix length an IPv6 netmask stands for: its leading one bits. Nil unless it
        /// is 16 bytes of ones then zeros.
        static func prefixLength(ofNetmask netmask: [UInt8]) -> Int? {
            guard netmask.count == 16 else { return nil }
            let whole = netmask.prefix { $0 == 0xFF }.count
            guard whole < 16 else { return 128 }
            let ones = (~netmask[whole]).leadingZeroBitCount
            // The partial byte is ones then zeros, and nothing is set after it.
            guard netmask[whole] == UInt8(truncatingIfNeeded: 0xFF << (8 - ones)), netmask[(whole + 1)...].allSatisfy({ $0 == 0 }) else {
                return nil
            }
            return whole * 8 + ones
        }

        /// Whether `target` is in one of the IPv4 networks, or is the far end of a link.
        func holds(_ target: UInt32) -> Bool {
            ipv4.contains { target == $0.peer || isAddress(target, inNetwork: $0.address, netmask: $0.netmask) }
        }

        /// Whether `address` may be on one of this device's networks. True as well when no
        /// network can be listed, when a network of its family couldn't be read, or when
        /// the text isn't an address: unknown is not "elsewhere". A NAT64 address is where
        /// the IPv4 address inside it is.
        func mayHold(_ address: String) -> Bool {
            guard !(ipv4.isEmpty && ipv6.isEmpty) else { return true }
            if let target = ipv4ToUInt32(address) {
                return isIPv4Incomplete || holds(target)
            }
            guard let bytes = ipv6Bytes(String(address.prefix { $0 != "%" })) else { return true }
            if let embedded = nat64IPv4(bytes), isIPv4Incomplete || holds(embedded) {
                return true
            }
            return isIPv6Incomplete || ipv6.contains { $0.peer == bytes || isAddress(bytes, inPrefix: $0.address, length: $0.prefixLength) }
        }

        /// The networks of every interface that is up, bar loopback.
        static func current() -> LocalNetworks {
            var ifaddr: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return LocalNetworks(ipv4: []) }
            defer { freeifaddrs(ifaddr) }

            func bytes(_ address: UnsafeMutablePointer<sockaddr>?, family: Int32) -> [UInt8]? {
                guard let address else { return nil }
                if family == AF_INET {
                    var value = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                    return withUnsafeBytes(of: &value) { Array($0) }
                }
                var value = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
                return withUnsafeBytes(of: &value) { Array($0) }
            }

            var records: [InterfaceRecord] = []
            for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
                let interface = pointer.pointee
                let flags = Int32(interface.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
                let family = Int32(interface.ifa_addr?.pointee.sa_family ?? 0)
                guard family == AF_INET || family == AF_INET6, let address = bytes(interface.ifa_addr, family: family) else { continue }
                let isPointToPoint = flags & IFF_POINTOPOINT != 0
                records.append(InterfaceRecord(
                    family: family, address: address, netmask: bytes(interface.ifa_netmask, family: family),
                    peer: isPointToPoint ? bytes(interface.ifa_dstaddr, family: family) : nil, isPointToPoint: isPointToPoint
                ))
            }
            return LocalNetworks(records: records)
        }
    }
}
