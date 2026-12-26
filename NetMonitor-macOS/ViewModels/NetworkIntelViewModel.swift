//
//  NetworkIntelViewModel.swift
//  NetMonitor
//

import Foundation
import NetMonitorCore
import Observation

/// Loads what the Network Intel card shows: TCP connection counts, the DNS resolver
/// with its lookup time, and the events drawn from them.
@MainActor
@Observable
final class NetworkIntelViewModel {
    struct ConnectionCounts: Equatable {
        var active = 0
        var established = 0
        var listening = 0
        var timeWait = 0
    }

    struct NetEvent: Identifiable {
        enum Severity: Equatable {
            case warning, neutral, success
        }

        let id = UUID()
        let icon: String
        let text: String
        let time: String
        let severity: Severity
    }

    /// How the DNS lookup time reads.
    enum DNSHealth: Equatable {
        case unknown, good, fair, slow, bad

        init(latencyMs: Double?) {
            guard let ms = latencyMs else {
                self = .unknown
                return
            }
            if ms < 20 {
                self = .good
            } else if ms < 50 {
                self = .fair
            } else if ms < 100 {
                self = .slow
            } else {
                self = .bad
            }
        }
    }

    /// Nil when unknown: netstat printed nothing, or has never been read (#855).
    private(set) var counts: ConnectionCounts?
    private(set) var dnsLatencyMs: Double?
    private(set) var dnsResolver = "—"
    private(set) var recentEvents: [NetEvent] = []
    private(set) var isLoading = true

    var dnsHealth: DNSHealth {
        DNSHealth(latencyMs: dnsLatencyMs)
    }

    /// Makes the runner for one command. Each command gets its own, as the card did.
    private let makeRunner: () -> any CommandRunning
    /// The text of the system's resolver configuration, or nil when it can't be read.
    private let resolverConfiguration: () -> String?

    init(
        makeRunner: @escaping () -> any CommandRunning = { ShellCommandRunner() },
        resolverConfiguration: @escaping () -> String? = {
            try? String(contentsOfFile: "/etc/resolv.conf", encoding: .utf8)
        }
    ) {
        self.makeRunner = makeRunner
        self.resolverConfiguration = resolverConfiguration
    }

    func update() async {
        let latency = await measureDNS()
        let netstat = await readNetstat()

        // Nothing suspends from here on, so the readings and their events reach the card together (#855).
        dnsLatencyMs = latency
        if let line = resolverConfiguration()?.components(separatedBy: .newlines)
            .first(where: { $0.hasPrefix("nameserver") }) {
            dnsResolver = line.replacingOccurrences(of: "nameserver ", with: "").trimmingCharacters(in: .whitespaces)
        }
        // A failed netstat leaves the last counts on the card.
        if let netstat {
            let isEmpty = netstat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            counts = isEmpty ? nil : Self.connectionCounts(netstat: netstat)
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        recentEvents = Self.events(counts: counts, dnsLatencyMs: dnsLatencyMs, time: formatter.string(from: Date()))
        isLoading = false
    }

    // MARK: - Connections

    private func readNetstat() async -> String? {
        try? await makeRunner().run("/usr/sbin/netstat", arguments: ["-a", "-n", "-p", "tcp"], timeout: 5).stdout
    }

    static func connectionCounts(netstat output: String) -> ConnectionCounts {
        var counts = ConnectionCounts()
        for line in output.components(separatedBy: .newlines) {
            if line.contains("ESTABLISHED") {
                counts.established += 1
                counts.active += 1
            } else if line.contains("LISTEN") {
                counts.listening += 1
            } else if line.contains("TIME_WAIT") {
                counts.timeWait += 1
                counts.active += 1
            } else if line.contains("CLOSE_WAIT") || line.contains("SYN_SENT") ||
                line.contains("SYN_RCVD") || line.contains("FIN_WAIT") {
                counts.active += 1
            }
        }
        return counts
    }

    // MARK: - DNS

    /// The time one lookup took, or nil when it failed.
    private func measureDNS() async -> Double? {
        // Timed through dig: CFHostStartInfoResolution is synchronous and can hang indefinitely.
        let start = ContinuousClock.now
        guard await (try? makeRunner().run(
            "/usr/bin/dig",
            arguments: ["+time=2", "+tries=1", "+short", "apple.com"],
            timeout: 3
        )) != nil else {
            return nil
        }
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
    }

    // MARK: - Events

    static func events(counts known: ConnectionCounts?, dnsLatencyMs: Double?, time: String) -> [NetEvent] {
        let counts = known ?? ConnectionCounts()
        var events: [NetEvent] = []

        if counts.established > 50 {
            events.append(NetEvent(icon: "exclamationmark.triangle", text: "\(counts.established) active connections — high load", time: time, severity: .warning))
        }

        if counts.timeWait > 20 {
            events.append(NetEvent(icon: "clock.arrow.circlepath", text: "\(counts.timeWait) connections in TIME_WAIT", time: time, severity: .neutral))
        }

        if let ms = dnsLatencyMs, ms > 50 {
            events.append(NetEvent(icon: "exclamationmark.circle", text: "DNS latency elevated: \(Int(ms))ms", time: time, severity: .warning))
        }

        if known == nil {
            events.append(NetEvent(icon: "questionmark.circle", text: "Connection counts unavailable", time: time, severity: .neutral))
        } else if events.isEmpty {
            events.append(NetEvent(icon: "checkmark.shield", text: "All systems nominal", time: time, severity: .success))
        }

        return events
    }
}
