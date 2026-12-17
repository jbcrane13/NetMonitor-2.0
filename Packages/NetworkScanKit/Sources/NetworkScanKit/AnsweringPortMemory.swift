import os

/// The port each address last answered a TCP connect on, kept between scans (#728).
///
/// The TCP probe asks a listed device on one port at a time. A device that answers on one
/// port only is found at once when that port is tried first, so the phase starts each
/// device on the port this remembers. In memory only: empty after launch, and a wrong
/// entry (the address went to another device) costs one connect before it is dropped.
final class AnsweringPortMemory: Sendable {
    /// The memory the apps' scans share.
    static let shared = AnsweringPortMemory()

    /// More addresses than the largest subnet the scanner accepts (/17) never arrive in
    /// one scan; past this the memory starts again instead of growing without limit.
    static let capacity = 32768

    private let ports = OSAllocatedUnfairLock(initialState: [String: UInt16]())

    func port(for ip: String) -> UInt16? {
        ports.withLock { $0[ip] }
    }

    func remember(_ port: UInt16, for ip: String) {
        ports.withLock { ports in
            if ports.count >= Self.capacity, ports[ip] == nil {
                ports.removeAll()
            }
            ports[ip] = port
        }
    }

    func forget(_ ip: String) {
        ports.withLock { _ = $0.removeValue(forKey: ip) }
    }
}
