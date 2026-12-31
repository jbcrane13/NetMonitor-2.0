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
    /// UserDefaults key to track if default targets have been seeded
    static let userDefaultsKey = "netmonitor.hasSeededDefaultTargets"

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

    /// Seed default targets if this is the first launch
    /// - Parameter modelContext: SwiftData model context for persistence
    @MainActor static func seedIfNeeded(modelContext: ModelContext) async {
        // Check if we've already seeded
        guard !UserDefaults.standard.bool(forKey: userDefaultsKey) else {
            return
        }

        // Check if database already has targets (safety check)
        let descriptor = FetchDescriptor<NetworkTarget>()
        let existingCount = (try? modelContext.fetchCount(descriptor)) ?? 0

        guard existingCount == 0 else {
            // Database has targets, mark as seeded to avoid future checks
            UserDefaults.standard.set(true, forKey: userDefaultsKey)
            return
        }

        // Detect gateway IP
        let gatewayIP = await detectGatewayIP()

        // Insert default targets
        for (name, host, targetProtocol, interval) in defaultTargets {
            // Skip gateway target if detection failed
            if host == "GATEWAY_IP" && gatewayIP == nil {
                continue
            }

            let finalHost = host == "GATEWAY_IP" ? (gatewayIP ?? host) : host

            let target = NetworkTarget(
                name: name,
                host: finalHost,
                targetProtocol: targetProtocol,
                checkInterval: interval,
                timeout: 3.0,
                isEnabled: true
            )

            modelContext.insert(target)
        }

        // Save changes
        do {
            try modelContext.save()
        } catch {
            Logger.data.error("Failed to save default targets: \(error)")
        }

        // Mark as seeded
        UserDefaults.standard.set(true, forKey: userDefaultsKey)
    }

    /// Whether `target` is the "Gateway" added at first launch. Nothing marks it, so by all the app gave it, and by the
    /// other targets added in the same moment: the user adds a device named "Gateway" by itself.
    static func isStartingGateway(_ target: NetworkTarget) -> Bool {
        guard target.name == "Gateway", target.targetProtocol == .icmp, target.port == nil,
              target.checkInterval == 30, target.timeout == 3 else { return false }
        let (from, to) = (target.createdAt - 1, target.createdAt + 1)
        let together = FetchDescriptor<NetworkTarget>(predicate: #Predicate { $0.createdAt > from && $0.createdAt < to })
        return ((try? target.modelContext?.fetchCount(together)) ?? 0) > 1
    }

    /// The router of a wired (VLAN and bond too), Wi-Fi or hotspot network this Mac is on. Its own route must name it: a VPN's address can be in that network.
    static func currentRouter(
        routed: String? = NetworkUtilities.detectRoutedGateway(), routerOf: (String) -> String? = NetworkUtilities.detectRouter(ofInterface:),
        networks: [NetworkProfile] = NetworkProfileManager.detectActiveProfiles()
    ) -> String? {
        let own = networks.filter { ["en", "bridge", "vlan", "bond"].contains(where: $0.interfaceName.hasPrefix) }
        return routed.flatMap { ip in own.contains { $0.network.contains(ipAddress: ip) && routerOf($0.interfaceName) == ip } ? ip : nil }
    }

    /// Detect the default gateway IP address using netstat
    /// - Returns: Gateway IP address or nil if detection fails
    static func detectGatewayIP(runner: any CommandRunning = ShellCommandRunner()) async -> String? {
        do {
            let output = try await runner.run(
                "/usr/sbin/netstat",
                arguments: ["-nr"],
                timeout: 5
            )

            // Parse netstat output to find default gateway
            // Looking for lines like: "default            192.168.1.1        UGScg          en0"
            let lines = output.stdout.components(separatedBy: .newlines)

            for line in lines {
                let components = line.components(separatedBy: .whitespaces)
                    .filter { !$0.isEmpty }

                // Look for "default" in first column and valid IP in second
                if components.count >= 2 && components[0] == "default" {
                    let potentialIP = components[1]

                    // Basic IPv4 validation (x.x.x.x format)
                    if isValidIPv4Address(potentialIP) {
                        return potentialIP
                    }
                }
            }

            return nil
        } catch {
            // If gateway detection fails, return nil to skip gateway target
            return nil
        }
    }

}
