import Foundation

extension NetworkUtilities {
    /// The default route's router; nil when it isn't on a network of this device's own, as a VPN's isn't.
    public static func detectLocalRouter() -> String? {
        localRouter(detectRoutedGateway(), on: .current())
    }

    static func localRouter(_ router: String?, on networks: LocalNetworks) -> String? {
        guard let router, let address = ipv4ToUInt32(router) else { return nil }
        return networks.ipv4.contains { !$0.isPointToPoint && isAddress(address, inNetwork: $0.address, netmask: $0.netmask) } ? router : nil
    }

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
        /// On a loopback interface: one of this device's own addresses, not a network.
        var isLoopback = false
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
        /// Addresses on loopback interfaces. Each is this device's own, whatever range it
        /// is numbered from, so it is held; its netmask is no network, and it proves nothing
        /// on-link.
        var ownIPv4: [UInt32] = []
        var ownIPv6: [[UInt8]] = []

        init(ipv4: [InterfaceAddress], ipv6: [IPv6Network] = [], isIPv4Incomplete: Bool = false, isIPv6Incomplete: Bool = false) {
            self.ipv4 = ipv4
            self.ipv6 = ipv6
            self.isIPv4Incomplete = isIPv4Incomplete
            self.isIPv6Incomplete = isIPv6Incomplete
        }

        /// Where the address starts in a socket address of `family`, and how long it is.
        private static func addressRange(family: Int32) -> Range<Int> {
            family == AF_INET ? 4 ..< 8 : 8 ..< 24
        }

        /// The address in a socket address (its declared bytes, no more): nil unless it is
        /// of `family` and holds the whole address.
        static func addressBytes(_ socketAddress: [UInt8], family: Int32) -> [UInt8]? {
            let range = addressRange(family: family)
            guard socketAddress.count >= range.upperBound, Int(socketAddress[0]) == socketAddress.count, Int32(socketAddress[1]) == family else {
                return nil
            }
            return Array(socketAddress[range])
        }

        /// The far end of a point-to-point interface, from its socket address. Darwin gives
        /// a tunnel with no far end a socket address of no length: nil. One that has bytes
        /// but can't be read is no bytes, which marks the family unread.
        static func peerBytes(_ socketAddress: [UInt8], family: Int32) -> [UInt8]? {
            socketAddress.isEmpty ? nil : addressBytes(socketAddress, family: family) ?? []
        }

        /// The netmask in a socket address (its declared bytes, no more). Darwin can cut a
        /// netmask short after its last set byte (IPv4 netmasks of 6, 7 and 8 bytes were
        /// read on a Mac), so the bytes it doesn't hold are zero. Its family byte isn't
        /// relied on. Nil when it is longer than a socket address of `family`.
        static func netmaskBytes(_ socketAddress: [UInt8], family: Int32) -> [UInt8]? {
            let range = addressRange(family: family)
            let whole = family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size
            guard socketAddress.count <= whole, socketAddress.isEmpty || Int(socketAddress[0]) == socketAddress.count else { return nil }
            return range.map { $0 < socketAddress.count ? socketAddress[$0] : 0 }
        }

        /// The networks of `records`. A record whose netmask is missing or malformed keeps
        /// its address and its far end, as a network of that one address, and marks its
        /// family incomplete; so does one whose address or far end can't be read.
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
                    guard !record.isLoopback else {
                        ownIPv4.append(address)
                        continue
                    }
                    // A netmask is ones then zeros; one with a gap says nothing of the network.
                    let netmask = ipv4Value(record.netmask).flatMap { ~$0 & (~$0 &+ 1) == 0 ? $0 : nil }
                    let hasUnreadPeer = record.isPointToPoint && record.peer != nil && ipv4Value(record.peer) == nil
                    isIPv4Incomplete = isIPv4Incomplete || netmask == nil || hasUnreadPeer
                    ipv4.append(InterfaceAddress(
                        address: address, netmask: netmask ?? .max,
                        peer: record.isPointToPoint ? ipv4Value(record.peer) : nil, isPointToPoint: record.isPointToPoint
                    ))
                case AF_INET6:
                    guard record.address.count == 16 else {
                        isIPv6Incomplete = true
                        continue
                    }
                    guard !record.isLoopback else {
                        ownIPv6.append(record.address)
                        continue
                    }
                    let prefixLength = record.netmask.flatMap(Self.prefixLength(ofNetmask:))
                    let hasUnreadPeer = record.isPointToPoint && record.peer.map { $0.count != 16 } ?? false
                    isIPv6Incomplete = isIPv6Incomplete || prefixLength == nil || hasUnreadPeer
                    ipv6.append(IPv6Network(
                        address: record.address, prefixLength: prefixLength ?? 128,
                        peer: record.isPointToPoint ? record.peer.flatMap { $0.count == 16 ? $0 : nil } : nil
                    ))
                default:
                    // An up interface whose address doesn't name its family: it may be of either.
                    isIPv4Incomplete = true
                    isIPv6Incomplete = true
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
            ownIPv4.contains(target) || ipv4.contains { target == $0.peer || isAddress(target, inNetwork: $0.address, netmask: $0.netmask) }
        }

        /// Whether `address` may be on one of this device's networks. True as well when no
        /// network of its family is listed, when one couldn't be read, or when the text
        /// isn't an address: unknown is not "elsewhere", and a list with nothing of a
        /// family doesn't show that the device has no network of it. A NAT64 address is
        /// where the IPv4 address inside it is.
        func mayHold(_ address: String) -> Bool {
            let isIPv4Unknown = isIPv4Incomplete || ipv4.isEmpty
            if let target = ipv4ToUInt32(address) {
                return isIPv4Unknown || holds(target)
            }
            guard let bytes = ipv6Bytes(String(address.prefix { $0 != "%" })) else { return true }
            if let embedded = nat64IPv4(bytes), isIPv4Unknown || holds(embedded) {
                return true
            }
            guard !isIPv6Incomplete, !ipv6.isEmpty else { return true }
            return ownIPv6.contains(bytes) || ipv6.contains { $0.peer == bytes || isAddress(bytes, inPrefix: $0.address, length: $0.prefixLength) }
        }

        /// The networks of every interface that is up, and the addresses of loopback ones.
        static func current() -> LocalNetworks {
            var ifaddr: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return LocalNetworks(ipv4: []) }
            defer { freeifaddrs(ifaddr) }

            // Only the bytes a socket address says it has are read.
            func declared(_ address: UnsafeMutablePointer<sockaddr>?) -> [UInt8]? {
                address.map { Array(UnsafeRawBufferPointer(start: $0, count: Int(UnsafeRawPointer($0).load(as: UInt8.self)))) }
            }

            var records: [InterfaceRecord] = []
            for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
                let interface = pointer.pointee
                let flags = Int32(interface.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0 else { continue }
                // No address: nothing to list. One too short to name its family is kept, as
                // of no family, which marks both families unread.
                guard let address = declared(interface.ifa_addr) else { continue }
                let family = address.count >= 2 ? Int32(address[1]) : AF_UNSPEC
                guard family == AF_INET || family == AF_INET6 || address.count < 2 else { continue }
                let isPointToPoint = flags & IFF_POINTOPOINT != 0
                // An address or far end that can't be read is kept as no bytes, which marks
                // the family unread.
                records.append(InterfaceRecord(
                    family: family, address: addressBytes(address, family: family) ?? [],
                    netmask: declared(interface.ifa_netmask).flatMap { netmaskBytes($0, family: family) },
                    peer: isPointToPoint ? declared(interface.ifa_dstaddr).flatMap { peerBytes($0, family: family) } : nil,
                    isPointToPoint: isPointToPoint, isLoopback: flags & IFF_LOOPBACK != 0
                ))
            }
            return LocalNetworks(records: records)
        }
    }
}
