import Foundation
import Network

/// Shared context passed to every ``ScanPhase`` during a scan.
public struct ScanContext: Sendable {
    /// IP addresses to scan.
    public let hosts: [String]

    /// Returns `true` if the given IP belongs to the target subnet.
    public let subnetFilter: @Sendable (String) -> Bool

    /// The local device's IP address (excluded from probing).
    public let localIP: String?

    /// Restricts phases that build `NWParameters` to a specific interface type.
    /// `nil` means any interface — required for platforms (e.g. a wired Mac)
    /// where discovery must not be limited to Wi-Fi.
    public let requiredInterfaceType: NWInterface.InterfaceType?

    /// The caller's name for the network being scanned, if it has one. Phases that keep
    /// state between scans keep it under this name. It keeps networks the caller can tell
    /// apart from sharing state; it is not a network's identity. Two networks can have the
    /// same name, and `nil` is one name, so that state must hold up when scans of different
    /// networks share it.
    public let networkID: String?

    /// Whether the scan is still of the network it started on. A phase asks before it
    /// keeps anything it learned for later scans.
    public let isCurrent: @Sendable () async -> Bool

    public init(
        hosts: [String],
        subnetFilter: @escaping @Sendable (String) -> Bool,
        localIP: String?,
        requiredInterfaceType: NWInterface.InterfaceType? = nil,
        networkID: String? = nil,
        isCurrent: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.hosts = hosts
        self.subnetFilter = subnetFilter
        self.localIP = localIP
        self.requiredInterfaceType = requiredInterfaceType
        self.networkID = networkID
        self.isCurrent = isCurrent
    }
}
