//
//  DefaultTargetsProvider.swift
//  NetMonitor
//
//  Provides default monitoring targets for seeding on first launch.
//

import Foundation
import SwiftData
import NetMonitorCore
import NetworkScanKit
import os

/// Provides default monitoring targets for database seeding on first launch
enum DefaultTargetsProvider {
    /// Set while "Gateway" couldn't be added because no router was found.
    static let gatewayWaitsKey = "netmonitor.gatewayTargetWaitsForRouter"
    /// The ID of the "Gateway" the app added (#1141).
    static let gatewayIDKey = "netmonitor.startingGatewayTarget"

    /// Default targets to seed on first launch
    /// Gateway will be detected at runtime and replaced with actual IP
    static let defaultTargets: [(name: String, host: String, protocol: TargetProtocol, interval: TimeInterval)] = [
        ("Gateway", "GATEWAY_IP", .icmp, 30),      // Special: detect at runtime
        ("Cloudflare DNS", "1.1.1.1", .icmp, 30),
        ("Google DNS", "8.8.8.8", .icmp, 30),
        ("Quad9 DNS", "9.9.9.9", .icmp, 30),
        ("Google", "google.com", .https, 60),
        ("Apple", "apple.com", .https, 60)
    ]

    /// Adds the targets the app starts with when there are none: at the first launch, and after Clear All Data. Without a
    /// router then, "Gateway" waits and is added alone once there is one. Any other list stays as it is (#1146).
    /// `gatewayOnly` leaves an empty list to the next launch.
    @MainActor static func addMissing(
        to context: ModelContext,
        session: MonitoringSession? = nil,
        gatewayOnly: Bool = false,
        defaults: UserDefaults = .standard,
        findRouter: () -> String? = { currentRouter() }
    ) throws {
        do {
            // A store that can't be read isn't empty: this throws, and nothing is added.
            let saved = try context.fetch(FetchDescriptor<NetworkTarget>())
            guard saved.isEmpty ? !gatewayOnly : defaults.bool(forKey: gatewayWaitsKey) else { return }
            let router = findRouter()
            // In its own context: after a failed save, the app's would save them later, and nothing would check them.
            let new = ModelContext(context.container)
            new.autosaveEnabled = false // A failed save must not add these targets later.
            var gatewayID: UUID?
            for (name, host, targetProtocol, interval) in defaultTargets where saved.isEmpty || host == "GATEWAY_IP" {
                guard let address = host == "GATEWAY_IP" ? router : host,
                      !saved.contains(where: { $0.host == address || $0.name == name }) else { continue }
                let target = NetworkTarget(name: name, host: address, targetProtocol: targetProtocol, checkInterval: interval, timeout: 3.0)
                if host == "GATEWAY_IP" { gatewayID = target.id }
                new.insert(target)
            }
            try new.save()
            if let gatewayID { defaults.set(gatewayID.uuidString, forKey: gatewayIDKey) }
            defaults.set(router == nil, forKey: gatewayWaitsKey)
            for target in try context.fetch(FetchDescriptor<NetworkTarget>()) where !saved.contains(target) {
                session?.monitorAddedTarget(target)
            }
        } catch let error as NSError {
            Logger.data.error("Couldn't add the starting targets (\(error.domain, privacy: .public) \(error.code))")
            throw error
        }
    }

    /// Whether `target` is the "Gateway" the app added. Versions before #1141 didn't record which one that is: there, by all the
    /// app gave it, and by the other targets added in the same moment. The user adds a device named "Gateway" by itself.
    static func isStartingGateway(_ target: NetworkTarget, defaults: UserDefaults = .standard) -> Bool {
        if let recorded = defaults.string(forKey: gatewayIDKey).flatMap(UUID.init(uuidString:)) { return recorded == target.id }
        guard target.name == "Gateway", target.targetProtocol == .icmp, target.port == nil,
              target.checkInterval == 30, target.timeout == 3 else { return false }
        let (from, to) = (target.createdAt - 1, target.createdAt + 1)
        let together = FetchDescriptor<NetworkTarget>(predicate: #Predicate { $0.createdAt > from && $0.createdAt < to })
        return ((try? target.modelContext?.fetchCount(together)) ?? 0) > 1
    }

    /// The router the Mac's traffic goes through, if it is one of `currentRouters()`; nil while only a VPN has one.
    static func currentRouter(
        routed: String? = NetworkUtilities.detectRoutedGateway(), routers: Set<String> = currentRouters()
    ) -> String? {
        routed.flatMap { routers.contains($0) ? $0 : nil }
    }

    /// The routers of the wired (VLAN and bond too), Wi-Fi and hotspot networks the Mac is on. A VPN's doesn't count.
    static func currentRouters(
        routerOf: (String) -> String? = NetworkUtilities.detectRouter(ofInterface:),
        networks: [NetworkProfile] = NetworkProfileManager.detectActiveProfiles()
    ) -> Set<String> {
        let own = networks.map(\.interfaceName).filter { ["en", "bridge", "vlan", "bond"].contains(where: $0.hasPrefix) }
        return Set(own.compactMap(routerOf))
    }
}
