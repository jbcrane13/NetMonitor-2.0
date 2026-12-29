import Foundation
import NetMonitorCore
import NetworkScanKit

/// The coordinator's helpers that use none of its state (#1004).
extension DeviceDiscoveryCoordinator {
    /// Maps `ScanEngine` accumulator results to the macOS-local discovery type consumed
    /// by the sparse merge. `nonisolated` and `static` so tests (and the golden-row
    /// equivalence tests in particular) can call it without any coordinator instance.
    nonisolated static func mapDiscoveredDevices(_ devices: [DiscoveredDevice]) -> [LocalDiscoveredDevice] {
        devices.map { device in
            LocalDiscoveredDevice(
                ipAddress: device.ipAddress,
                macAddress: device.macAddress ?? "",
                hostname: device.hostname,
                vendor: device.vendor,
                openPorts: device.openPorts,
                latency: device.latency,
                isCached: device.isCached,
                identity: device.identity
            )
        }
    }

    /// Pings `host` (3 probes, 2s timeout each) via `/sbin/ping` and returns the minimum
    /// observed latency, or `nil` if unreachable. `ShellPingLatencyPhase`'s default
    /// `pinger` — the ADR-003 fallback for devices `ICMPLatencyPhase` didn't cover (E3).
    nonisolated static func shellPing(host: String) async -> Double? {
        let pingService = ShellPingService()
        let result = try? await pingService.ping(host: host, count: 3, timeout: 2)
        return result?.isReachable == true ? result?.minLatency : nil
    }

    /// BSD interface names probed, in order, when no `NetworkProfile` is active yet.
    /// Widened from `ARPScannerService.getLocalNetworkInfo`'s `["en0", "en1"]` to
    /// `en0...en9` for the same reason: the primary LAN interface isn't always en0.
    nonisolated private static let fallbackInterfaceCandidates: [String] = (0...9).map { "en\($0)" }

    /// Picks the first candidate interface that currently has a live IPv4 network.
    /// `networkProvider` defaults to the real `NetworkUtilities.detectLocalIPv4Network(interface:)`
    /// but is injectable so this selection logic is unit-testable without real interface
    /// syscalls (see `DeviceDiscoveryCoordinatorTests`).
    nonisolated static func selectFallbackInterface(
        candidates: [String] = DeviceDiscoveryCoordinator.fallbackInterfaceCandidates,
        networkProvider: (String) -> NetworkUtilities.IPv4Network? = { NetworkUtilities.detectLocalIPv4Network(interface: $0) }
    ) -> String? {
        candidates.first { networkProvider($0) != nil }
    }
}
