import Foundation
import Synchronization

/// Resolves device hostnames using DNS PTR lookup off the main actor.
public final class DeviceNameResolver: Sendable {
    // Eight lookups per scan phase. Allow a second batch, but do not enqueue
    // more work if the system resolver is stuck. Only a returning worker frees a slot.
    private static let lookupSlots = Mutex(16)
    private let timeout: Duration
    private let lookup: @Sendable (String) -> String?

    public convenience init() {
        self.init(timeout: .seconds(3), lookup: Self.systemLookup)
    }

    init(timeout: Duration, lookup: @escaping @Sendable (String) -> String?) {
        self.timeout = timeout
        self.lookup = lookup
    }

    /// Returns a PTR name if it arrives within the deadline.
    public func resolve(ipAddress: String) async -> String? {
        await AsyncDeadline.run(for: timeout) {
            await self.performLookup(ipAddress: ipAddress)
        }.flatMap { $0 }
    }

    private func performLookup(ipAddress: String) async -> String? {
        guard !Task.isCancelled else { return nil }
        let hasSlot = Self.lookupSlots.withLock { slots in
            guard slots > 0 else { return false }
            slots -= 1
            return true
        }
        guard hasSlot else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let name = self.lookup(ipAddress)
                Self.lookupSlots.withLock { $0 += 1 }
                continuation.resume(returning: name)
            }
        }
    }

    private static func systemLookup(_ ipAddress: String) -> String? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)

        guard inet_pton(AF_INET, ipAddress, &addr.sin_addr) == 1 else {
            return nil
        }

        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))

        let result = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                getnameinfo(
                    sockaddrPtr,
                    socklen_t(MemoryLayout<sockaddr_in>.size),
                    &hostname,
                    socklen_t(hostname.count),
                    nil, 0,
                    0
                )
            }
        }

        guard result == 0 else { return nil }
        let length = strnlen(hostname, hostname.count)
        let bytes = hostname.prefix(length).map { UInt8(bitPattern: $0) }
        guard let name = String(bytes: bytes, encoding: .utf8) else { return nil }
        // getnameinfo returns the IP itself if no reverse DNS exists.
        return name.isEmpty || name == ipAddress ? nil : name
    }
}
