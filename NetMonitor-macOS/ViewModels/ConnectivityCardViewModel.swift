//
//  ConnectivityCardViewModel.swift
//  NetMonitor
//

import Foundation
import Observation
import Darwin

@MainActor
@Observable
final class ConnectivityCardViewModel {
    private(set) var publicIP: String?
    var loadError: String?

    private(set) var dnsServers: String = "—"
    private(set) var hasIPv6: Bool = false
    /// key = anchor name ("Google", "Cloudflare", etc.)
    /// value = Optional<Double>: nil means not yet measured, .some(nil) means unreachable, .some(latency) means live
    private(set) var anchorLatencies: [String: Double?] = [:]

    /// One anchor's round-trip time in ms, or nil when it doesn't answer.
    typealias AnchorPing = @Sendable (_ host: String) async -> Double?

    private let service: any PublicIPLookupServiceProtocol
    /// Pings the public anchors; tests pass a stand-in so `load()` sends nothing.
    private let anchorPing: AnchorPing
    private var anchorRefreshTask: Task<Void, Never>?

    init(
        service: any PublicIPLookupServiceProtocol = PublicIPLookupService(),
        anchorPing: @escaping AnchorPing = ConnectivityCardViewModel.shellAnchorPing
    ) {
        self.service = service
        self.anchorPing = anchorPing
    }

    func load(pingInterval: Duration = .seconds(60)) async {
        async let publicIPTask: () = loadPublicIP()
        loadDNS()
        loadIPv6()
        // Started first: a slow lookup must not hold them up.
        await pingAllAnchors(every: pingInterval)
        await publicIPTask
    }

    // MARK: - Public IP

    private func loadPublicIP() async {
        publicIP = nil
        loadError = nil
        do {
            publicIP = try await service.lookup()
        } catch {
            loadError = error.localizedDescription
        }
    }

    // MARK: - DNS

    private func loadDNS() {
        guard let content = try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8) else {
            dnsServers = "System DNS"
            return
        }
        let nameservers = content
            .components(separatedBy: .newlines)
            .filter { $0.hasPrefix("nameserver") }
            .compactMap { line -> String? in
                let parts = line.split(separator: " ", maxSplits: 1)
                guard parts.count == 2 else { return nil }
                return String(parts[1]).trimmingCharacters(in: .whitespaces)
            }
            .prefix(2)
        if nameservers.isEmpty {
            dnsServers = "System DNS"
        } else {
            dnsServers = nameservers.joined(separator: " · ")
        }
    }

    // MARK: - IPv6

    private func loadIPv6() {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            hasIPv6 = false
            return
        }
        defer { freeifaddrs(firstAddr) }

        var found = false
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let addr = cursor {
            let flags = Int32(addr.pointee.ifa_flags)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let family = addr.pointee.ifa_addr?.pointee.sa_family ?? 0

            if !isLoopback && family == UInt8(AF_INET6) {
                found = true
                break
            }
            cursor = addr.pointee.ifa_next
        }
        hasIPv6 = found
    }

    // MARK: - Anchor Pings

    private static let anchors: [(name: String, host: String)] = [
        ("Google", "8.8.8.8"),
        ("Cloudflare", "1.1.1.1"),
        ("AWS", "52.94.236.248"),
        ("Apple", "17.253.144.10"),
    ]

    private func pingAllAnchors(every interval: Duration) async {
        anchorRefreshTask?.cancel()
        anchorRefreshTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                await self.runAnchorPings()
                try? await Task.sleep(for: interval)
            } while !Task.isCancelled
        }
    }

    /// The app's anchor ping: one `/sbin/ping` through `ShellPingService`.
    nonisolated static let shellAnchorPing: AnchorPing = { host in
        do {
            let result = try await ShellPingService().ping(host: host, count: 1, timeout: 3)
            return result.isReachable ? result.avgLatency : nil
        } catch {
            return nil
        }
    }

    private func runAnchorPings() async {
        let anchorPing = self.anchorPing
        await withTaskGroup(of: (String, Double?).self) { group in
            for anchor in Self.anchors {
                group.addTask {
                    await (anchor.name, anchorPing(anchor.host))
                }
            }
            for await (name, latency) in group {
                anchorLatencies[name] = .some(latency)
            }
        }
    }
}
