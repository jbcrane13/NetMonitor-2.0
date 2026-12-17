import NetMonitorCore

/// What became of a scan a caller asked the discovery service for directly.
enum RequestedScan: Equatable {
    /// It ran to the end and was published.
    case completed
    /// It was dropped: the network path changed while it ran (#628).
    case dropped
    /// The service did not start it (another scan was running), or it was stopped.
    case notStarted
}

@MainActor
extension DeviceDiscoveryServiceProtocol {
    /// Asks for a scan of `profile` and says what became of it.
    func requestedScan(profile: NetworkProfile?) async -> RequestedScan {
        let dropped = droppedScanCount
        await scanNetwork(profile: profile)
        return droppedScanCount == dropped ? .completed : .dropped
    }
}
