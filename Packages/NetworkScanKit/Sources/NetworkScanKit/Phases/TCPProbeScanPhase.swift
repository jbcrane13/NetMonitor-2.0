import Foundation
import Network
import os.log

private let logger = Logger(subsystem: "com.netmonitor.scankit", category: "TCPProbe")

/// Discovers devices by attempting TCP connections to common service ports.
///
/// Skips IPs already found by earlier phases (ARP, Bonjour) to avoid redundant probes.
/// Uses adaptive RTT-based timeouts that converge from conservative base values
/// to network-appropriate timeouts as successful connections are observed.
public struct TCPProbeScanPhase: ScanPhase, Sendable {
    public let id: ScanPhaseID = .tcpProbe
    public let displayName = "Probing ports…"
    public let weight: Double = 0.55

    /// Maximum number of hosts probed concurrently.
    let maxConcurrentHosts: Int

    /// Stage 1 ports: high-yield services for most LAN devices.
    static let primaryProbePorts: [UInt16] = [80, 443, 22, 445]

    /// Stage 2 ports: broaden coverage for IoT, printers, media devices, and Apple services.
    /// 5353 is not here: it is the mDNS port and is UDP, so a TCP knock there rarely answers (#380).
    static let secondaryProbePorts: [UInt16] = [7000, 8080, 8443, 62078, 9100, 1883, 554, 548]

    private static let maxConcurrentPortProbes = 3

    /// Base timeout for primary ports (ms), used until adaptive tracker converges.
    private static let basePrimaryTimeout: Double = 500
    /// Base timeout for secondary ports (ms).
    private static let baseSecondaryTimeout: Double = 800

    /// Hosts whose latency is read at the same time in the latency pass. A reading includes the
    /// time its connection waits behind the others in flight, so this stays low (#728).
    private static let latencyPassConcurrency = 4

    /// Readings taken per device in the latency pass; the lowest is kept.
    private static let latencySampleCount = 3

    /// Share of the phase's progress that discovery fills; the latency pass fills the rest.
    private static let discoveryProgressShare = 0.9

    /// One timed TCP connect to a port; `nil` when the port didn't answer in time.
    typealias TimedConnect = @Sendable (
        _ ip: String,
        _ port: UInt16,
        _ timeout: Duration,
        _ interface: NWInterface.InterfaceType?
    ) async -> Double?

    /// One TCP connect of the sweep of unlisted hosts, its wait for a connection slot included.
    typealias SweepConnect = @Sendable (String, UInt16, Duration, NWInterface.InterfaceType?) async -> PortProbeOutcome

    /// How long the latency pass may run.
    private let latencyPassBudget: Duration
    /// How long the second tries may run.
    private let secondTriesBudget: Duration
    private let budget: ConnectionBudget
    private let timedConnect: TimedConnect
    private let sweepConnect: SweepConnect

    public init(maxConcurrentHosts: Int = 40) {
        self.init(maxConcurrentHosts: maxConcurrentHosts, timedConnect: Self.singlePortLatencyProbe)
    }

    /// Test seam: replaces the timed connect used on already-known devices and in the latency
    /// pass, the connection budget those connects draw on, the time budgets, and the sweep's connect.
    init(
        maxConcurrentHosts: Int = 40,
        latencyPassBudget: Duration = .seconds(10),
        secondTriesBudget: Duration = .milliseconds(4500),
        budget: ConnectionBudget = .shared,
        sweepConnect: @escaping SweepConnect = Self.probePort,
        timedConnect: @escaping TimedConnect
    ) {
        self.maxConcurrentHosts = maxConcurrentHosts
        self.latencyPassBudget = latencyPassBudget
        self.secondTriesBudget = secondTriesBudget
        self.budget = budget
        self.timedConnect = timedConnect
        self.sweepConnect = sweepConnect
    }

    public func execute(
        context: ScanContext,
        accumulator: ScanAccumulator,
        onProgress: @Sendable (Double) async -> Void
    ) async {
        guard !Task.isCancelled else { return }
        await onProgress(0.0)

        // Skip IPs already found by earlier phases
        let knownIPs = await accumulator.knownIPs()
        let hostsToProbe = knownIPs.isEmpty
            ? context.hosts
            : context.hosts.filter { !knownIPs.contains($0) }

        // Shared so the latency step's timeouts adapt to RTTs the probe loop measured.
        let tracker = RTTTracker()

        // When earlier phases already know every host, skip only the probe loop: known
        // devices that drop ICMP but answer TCP still need the latency step below, or
        // they would stay cached (#378).
        var answered: [AnsweredHost] = []
        if !hostsToProbe.isEmpty {
            answered = await probeUnknownHosts(
                hostsToProbe,
                knownCount: knownIPs.count,
                tracker: tracker,
                context: context,
                accumulator: accumulator,
                onProgress: onProgress
            )
        }

        // Enrich already-known devices with latency via lightweight single-port probe
        guard !Task.isCancelled else { return }
        let ipsNeedingLatency = await accumulator.ipsWithoutLatency()
        var silentAfterShortTry: [String] = []
        if !ipsNeedingLatency.isEmpty {
            answered += await enrichLatency(
                ips: ipsNeedingLatency,
                silentAfterShortTry: &silentAfterShortTry,
                tracker: tracker,
                accumulator: accumulator,
                requiredInterfaceType: context.requiredInterfaceType
            )
        }

        // Both steps above run many connections at once, so the figures they published include
        // the app's own queueing. Read them again with few connections in flight (#728).
        await lowerLatencies(
            of: answered,
            tracker: tracker,
            accumulator: accumulator,
            requiredInterfaceType: context.requiredInterfaceType,
            onProgress: onProgress
        )

        // Last, so it takes no time from the steps above (#801).
        await tryAgain(silentAfterShortTry, tracker: tracker, accumulator: accumulator, interface: context.requiredInterfaceType)

        await onProgress(1.0)
    }

    /// A host, the port on it that answered a TCP connect (a handshake or a reset), and how
    /// long that took.
    private struct AnsweredHost {
        let ip: String
        let port: UInt16
        let latency: Double
    }

    private func probeUnknownHosts(
        _ hostsToProbe: [String],
        knownCount: Int,
        tracker: RTTTracker,
        context: ScanContext,
        accumulator: ScanAccumulator,
        onProgress: @Sendable (Double) async -> Void
    ) async -> [AnsweredHost] {
        let total = hostsToProbe.count
        let concurrencyLimit = ThermalThrottleMonitor.shared.effectiveLimit(from: maxConcurrentHosts)
        var scannedCount = 0
        var found: [AnsweredHost] = []
        let started = ContinuousClock.now

        await forEachBounded(hostsToProbe, limit: concurrencyLimit, operation: { ip in
            await Self.probeHost(ip, tracker: tracker) { await sweepConnect($0, $1, $2, context.requiredInterfaceType) }
        }, onResult: { host in
            scannedCount += 1

            if let host {
                found.append(host)
                await accumulator.upsert(DiscoveredDevice(ipAddress: host.ip, latency: host.latency, discoveredAt: Date()))
            }

            let progress = Double(scannedCount) / Double(max(total, 1))
            await onProgress(progress * Self.discoveryProgressShare)
        })

        // Counts only, no addresses: how much this step adds over ARP and Bonjour (#380).
        let elapsedMs = Int((ContinuousClock.now - started) / .milliseconds(1))
        logger.notice(
            "TCP probe: \(found.count, privacy: .public) new of \(total, privacy: .public) probed (\(knownCount, privacy: .public) already known) in \(elapsedMs, privacy: .public) ms"
        )
        return found
    }

    // MARK: - Probe logic

    /// Result of probing a group of ports on a single host.
    private enum ProbeGroupResult {
        case reachable(port: UInt16, latency: Double)
        case allTimedOut
        case allFailed
    }

    /// Per-port probe outcome.
    enum PortProbeOutcome {
        case reachable(latency: Double)
        case refused(latency: Double)
        case timeout
        case failed
    }

    /// Probe a host with staged port groups, using adaptive timeouts from the RTT tracker.
    private static func probeHost(
        _ ip: String,
        tracker: RTTTracker,
        connect: @escaping @Sendable (String, UInt16, Duration) async -> PortProbeOutcome
    ) async -> AnsweredHost? {
        guard !Task.isCancelled else { return nil }
        let primaryTimeoutMs = await tracker.adaptiveTimeout(base: basePrimaryTimeout)
        let primaryResult = await probePortGroup(
            ip: ip,
            ports: primaryProbePorts,
            timeout: .milliseconds(primaryTimeoutMs),
            maxConcurrentPorts: maxConcurrentPortProbes,
            tracker: tracker,
            connect: connect
        )

        switch primaryResult {
        case .reachable(let port, let latency):
            return AnsweredHost(ip: ip, port: port, latency: latency)
        case .allTimedOut, .allFailed:
            break
        }

        guard !Task.isCancelled else { return nil }

        let secondaryTimeoutMs = await tracker.adaptiveTimeout(base: baseSecondaryTimeout)
        let secondaryResult = await probePortGroup(
            ip: ip,
            ports: secondaryProbePorts,
            timeout: .milliseconds(secondaryTimeoutMs),
            maxConcurrentPorts: maxConcurrentPortProbes,
            tracker: tracker,
            connect: connect
        )

        if case .reachable(let port, let latency) = secondaryResult {
            return AnsweredHost(ip: ip, port: port, latency: latency)
        }

        return nil
    }

    private static func probePortGroup(
        ip: String,
        ports: [UInt16],
        timeout: Duration,
        maxConcurrentPorts: Int,
        tracker: RTTTracker,
        connect: @escaping @Sendable (String, UInt16, Duration) async -> PortProbeOutcome
    ) async -> ProbeGroupResult {
        guard !ports.isEmpty, !Task.isCancelled else { return .allFailed }

        return await withTaskGroup(of: (UInt16, PortProbeOutcome).self, returning: ProbeGroupResult.self) { group in
            var pending = 0
            var iterator = ports.makeIterator()
            var sawTimeout = false

            while pending < maxConcurrentPorts, let port = iterator.next() {
                pending += 1
                group.addTask {
                    await (port, connect(ip, port, timeout))
                }
            }

            while pending > 0 {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return .allFailed
                }
                guard let (port, outcome) = await group.next() else { break }
                pending -= 1

                switch outcome {
                case .reachable(let latency):
                    await tracker.recordRTT(latency)
                    group.cancelAll()
                    return .reachable(port: port, latency: latency)
                case .refused(let latency):
                    await tracker.recordRTT(latency)
                    group.cancelAll()
                    return .reachable(port: port, latency: latency)
                case .timeout:
                    sawTimeout = true
                case .failed:
                    break
                }

                if let port = iterator.next() {
                    pending += 1
                    group.addTask {
                        await (port, connect(ip, port, timeout))
                    }
                }
            }

            return sawTimeout ? .allTimedOut : .allFailed
        }
    }

    static func probePort(
        ip: String,
        port: UInt16,
        timeout: Duration,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> PortProbeOutcome {
        guard !Task.isCancelled else { return .failed }

        let result = await withConnectionSlot { () async -> PortProbeOutcome in
            let host = NWEndpoint.Host(ip)
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return .failed }
            let endpoint = NWEndpoint.hostPort(host: host, port: nwPort)
            let params = NWParameters.tcp
            if let requiredInterfaceType {
                params.requiredInterfaceType = requiredInterfaceType
            }

            let connection = NWConnection(to: endpoint, using: params)
            let startTime = Date()

            return await withNWConnection(connection, timeout: timeout, timeoutValue: .timeout) { state in
                let elapsed = Date().timeIntervalSince(startTime) * 1000
                switch state {
                case .ready:
                    return .complete(.reachable(latency: elapsed))
                case .failed(let error):
                    if case NWError.posix(let code) = error, code == .ECONNREFUSED {
                        return .complete(.refused(latency: elapsed))
                    }
                    return .complete(.failed)
                case .waiting(let error):
                    // Network reports a reset as ECONNREFUSED in .waiting, not .failed (#727);
                    // the reset still proves the host is there, as in `singlePortLatencyProbe`.
                    if case NWError.posix(let code) = error, code == .ECONNREFUSED {
                        return .complete(.refused(latency: elapsed))
                    }
                    return nil
                case .cancelled:
                    return .complete(.failed)
                default:
                    return nil
                }
            }
        }

        return result ?? .failed
    }
}

// MARK: - Latency enrichment

extension TCPProbeScanPhase {
    /// Quick single-port probes to measure latency for already-discovered devices
    /// that were found by ARP/Bonjour and skipped during the main probe loop.
    /// Adds the silent ones whose timeout had shrunk below the base to `silentAfterShortTry`.
    private func enrichLatency(
        ips: [String],
        silentAfterShortTry: inout [String],
        tracker: RTTTracker,
        accumulator: ScanAccumulator,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> [AnsweredHost] {
        let concurrencyLimit = ThermalThrottleMonitor.shared.effectiveLimit(from: maxConcurrentHosts)
        var found: [AnsweredHost] = []

        await forEachBounded(ips, limit: concurrencyLimit, operation: { ip -> (String, Double, AnsweredHost?) in
            let timeoutMs = await tracker.adaptiveTimeout(base: 500)
            let host = await quickLatencyProbe(ip: ip, timeout: .milliseconds(timeoutMs), requiredInterfaceType: requiredInterfaceType)
            return (ip, timeoutMs, host)
        }, onResult: { ip, timeoutMs, host in
            if let host {
                found.append(host)
                await accumulator.setLatency(ip: host.ip, value: host.latency, source: .tcpHandshake)
                await tracker.recordRTT(host.latency)
            } else if timeoutMs < 500 {
                silentAfterShortTry.append(ip)
            }
        })
        return found
    }

    /// Tries once more, with at least the base timeout, the devices that still have no latency: fast answers can
    /// shrink the shared timeout too far. Ends at a deadline: a try starts only if its whole timeout still fits.
    private func tryAgain(_ ips: [String], tracker: RTTTracker, accumulator: ScanAccumulator, interface: NWInterface.InterfaceType?) async {
        let withoutLatency = await Set(accumulator.ipsWithoutLatency())
        let timeout = await Duration.milliseconds(max(500, tracker.adaptiveTimeout(base: 500)))
        let concurrencyLimit = ThermalThrottleMonitor.shared.effectiveLimit(from: maxConcurrentHosts)
        let deadline = ContinuousClock.now + secondTriesBudget
        let lastStart = deadline - timeout
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                let ipsInTime = ips.lazy.filter(withoutLatency.contains).prefix { _ in ContinuousClock.now <= lastStart }
                await forEachBounded(ipsInTime, limit: concurrencyLimit, operation: { ip in
                    await quickLatencyProbe(ip: ip, timeout: timeout, lastStart: lastStart, requiredInterfaceType: interface)
                }, onResult: { host in
                    guard let host else { return }
                    let device = DiscoveredDevice(ipAddress: host.ip, latency: host.latency, discoveredAt: Date())
                    // Checks for a cancel and the deadline as it writes: the cancel can arrive after the deadline.
                    await accumulator.upsertAnsweredDevices { ContinuousClock.now < deadline ? [device] : [] }
                })
            }
            // Stops the tries still waiting for a connection slot.
            group.addTask { try? await Task.sleep(until: deadline, clock: .continuous) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Reads each device's latency again on the port that answered, a few hosts at a time, and
    /// keeps the lowest of ``latencySampleCount`` readings if it beats the published figure.
    ///
    /// It can only lower a figure: a device it doesn't reach before ``latencyPassBudget`` runs
    /// out or the scan ends, or whose port stops answering, keeps the one it was found with.
    /// At the cutoff no more devices are started, and those waiting for a connection slot or
    /// an answer stop waiting, so the next phase isn't held up.
    private func lowerLatencies(
        of hosts: [AnsweredHost],
        tracker: RTTTracker,
        accumulator: ScanAccumulator,
        requiredInterfaceType: NWInterface.InterfaceType?,
        onProgress: @Sendable (Double) async -> Void
    ) async {
        guard !hosts.isEmpty else { return }
        let concurrencyLimit = ThermalThrottleMonitor.shared.effectiveLimit(from: min(Self.latencyPassConcurrency, maxConcurrentHosts))
        let timeout = await Duration.milliseconds(tracker.adaptiveTimeout(base: 500))
        let started = ContinuousClock.now
        let deadline = started + latencyPassBudget
        let hostsInTime = hosts.lazy.prefix { _ in ContinuousClock.now < deadline }
        var finishedCount = 0
        var readCount = 0

        await forEachBounded(hostsInTime, limit: concurrencyLimit, operation: { host -> (String, Double?) in
            let latency = await lowestReading(
                of: host,
                timeout: timeout,
                deadline: deadline,
                requiredInterfaceType: requiredInterfaceType
            )
            return (host.ip, latency)
        }, onResult: { ip, latency in
            finishedCount += 1
            if let latency {
                readCount += 1
                await accumulator.lowerLatency(ip: ip, to: latency, source: .tcpHandshake)
            }
            // The phase reports 1.0 itself when it ends.
            if finishedCount < hosts.count {
                let share = Double(finishedCount) / Double(hosts.count)
                await onProgress(Self.discoveryProgressShare + (1 - Self.discoveryProgressShare) * share)
            }
        })

        let elapsedMs = Int((ContinuousClock.now - started) / .milliseconds(1))
        logger.notice(
            "TCP latency pass: read \(readCount, privacy: .public) of \(hosts.count, privacy: .public) devices in \(elapsedMs, privacy: .public) ms"
        )
    }

    /// The lowest of up to ``latencySampleCount`` readings on one connection slot; `nil` when
    /// there was none. At `deadline` it stops waiting and returns what it has.
    private func lowestReading(
        of host: AnsweredHost,
        timeout: Duration,
        deadline: ContinuousClock.Instant,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> Double? {
        await withTaskGroup(of: Double?.self, returning: Double?.self) { group in
            group.addTask {
                let lowest = await withConnectionSlot(budget: budget) { () async -> Double? in
                    var lowest: Double?
                    for _ in 0..<Self.latencySampleCount {
                        // A port that misses one reading isn't asked again.
                        guard !Task.isCancelled, ContinuousClock.now < deadline,
                              let reading = await timedConnect(host.ip, host.port, timeout, requiredInterfaceType)
                        else { break }
                        lowest = min(lowest ?? reading, reading)
                    }
                    return lowest
                }
                return lowest.flatMap(\.self)
            }
            group.addTask {
                try? await Task.sleep(until: deadline, clock: .continuous)
                return nil
            }

            // Whichever ends first, the readings or the time, stops the other.
            let first = await group.next().flatMap(\.self)
            group.cancelAll()
            let second = await group.next().flatMap(\.self)
            return first ?? second
        }
    }

    /// Ports to try for latency enrichment — ordered by likelihood of being open on LAN devices.
    /// Includes a random high port because most devices will RST on a closed ephemeral port
    /// even when they silently drop packets on well-known ports.
    private static let latencyProbePorts: [UInt16] = [80, 443, 22, UInt16.random(in: 33_000...44_000)]

    /// Multi-port TCP connect for latency measurement — tries common ports concurrently,
    /// returns as soon as any responds.
    private func quickLatencyProbe(
        ip: String,
        timeout: Duration,
        lastStart: ContinuousClock.Instant? = nil,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> AnsweredHost? {
        guard !Task.isCancelled, let host = await withConnectionSlot(budget: budget, { () async -> AnsweredHost? in
            await withTaskGroup(of: AnsweredHost?.self, returning: AnsweredHost?.self) { group in
                if let lastStart, ContinuousClock.now > lastStart { return nil }
                for port in Self.latencyProbePorts {
                    group.addTask {
                        await timedConnect(ip, port, timeout, requiredInterfaceType)
                            .map { AnsweredHost(ip: ip, port: port, latency: $0) }
                    }
                }

                // Return the first successful measurement
                for await result in group {
                    if let host = result {
                        group.cancelAll()
                        return host
                    }
                }
                return nil
            }
        }) else { return nil }
        return host
    }

    /// Single-port TCP connect for latency measurement.
    private static func singlePortLatencyProbe(
        ip: String,
        port: UInt16,
        timeout: Duration,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> Double? {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(ip), port: nwPort)
        let params = NWParameters.tcp
        if let requiredInterfaceType {
            params.requiredInterfaceType = requiredInterfaceType
        }

        let connection = NWConnection(to: endpoint, using: params)
        let startTime = Date()

        return await withNWConnection(connection, timeout: timeout, timeoutValue: nil) { state in
            let elapsed = Date().timeIntervalSince(startTime) * 1000
            switch state {
            case .ready:
                return .complete(elapsed)
            case .failed(let error):
                if case NWError.posix(let code) = error, code == .ECONNREFUSED {
                    return .complete(elapsed)
                }
                return .complete(nil)
            case .cancelled:
                return .complete(nil)
            case .waiting(let error):
                // Some devices report ECONNREFUSED in .waiting rather than .failed.
                // The RST still proves reachability, so capture the latency.
                if case NWError.posix(let code) = error, code == .ECONNREFUSED {
                    return .complete(elapsed)
                }
                return nil
            default:
                return nil
            }
        }
    }
}
