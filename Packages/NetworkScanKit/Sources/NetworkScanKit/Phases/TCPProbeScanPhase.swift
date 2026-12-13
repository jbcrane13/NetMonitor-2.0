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

    /// Hosts whose latency is read at the same time. A reading includes the time its
    /// connection waits behind the others in flight, so the latency pass keeps this low (#728).
    static let latencyPassConcurrency = 4

    /// Readings taken per device in the latency pass; the lowest is kept.
    static let latencySampleCount = 3

    /// One timed TCP connect to a port; `nil` when the port didn't answer in time.
    typealias TimedConnect = @Sendable (
        _ ip: String,
        _ port: UInt16,
        _ timeout: Duration,
        _ interface: NWInterface.InterfaceType?
    ) async -> Double?

    private let timedConnect: TimedConnect

    /// The engine's default deadline (30 s) fits discovery alone. The latency pass after it
    /// reads a few hosts at a time, so the phase asks for 30 s more; otherwise the engine
    /// cuts the pass and the devices it hadn't reached keep no latency (#728).
    public let timeout: Duration?

    /// How long the latency pass takes ``latencySampleCount`` readings per device. After
    /// that each remaining device gets one reading, so a slow network costs the later
    /// devices precision, not their latency.
    let latencyRefinementWindow: Duration

    public init(maxConcurrentHosts: Int = 40) {
        self.init(maxConcurrentHosts: maxConcurrentHosts, timedConnect: Self.connectAndTime)
    }

    /// Test seam: replaces the timed connect used to find a known device's answering port
    /// and to read latency, and lets a test shorten the refinement window.
    init(
        maxConcurrentHosts: Int = 40,
        latencyRefinementWindow: Duration = .seconds(10),
        timedConnect: @escaping TimedConnect
    ) {
        self.maxConcurrentHosts = maxConcurrentHosts
        self.latencyRefinementWindow = latencyRefinementWindow
        self.timedConnect = timedConnect
        timeout = .seconds(60)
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
        // devices that drop ICMP but answer TCP still need the latency steps below, or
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

        // Find a port that answers on devices earlier phases listed without a latency.
        guard !Task.isCancelled else { return }
        let probed = Set(answered.map(\.ip))
        let ipsNeedingPort = await accumulator.ipsWithoutLatency().filter { !probed.contains($0) }
        if !ipsNeedingPort.isEmpty {
            answered += await findAnsweringPorts(
                ips: ipsNeedingPort,
                tracker: tracker,
                accumulator: accumulator,
                requiredInterfaceType: context.requiredInterfaceType
            )
        }

        // Both steps above run many connections at once, so their timings include the
        // app's own queueing. Read latency again with few connections in flight (#728).
        guard !Task.isCancelled else { return }
        if !answered.isEmpty {
            await measureLatency(
                of: answered,
                tracker: tracker,
                accumulator: accumulator,
                requiredInterfaceType: context.requiredInterfaceType
            )
        }

        await onProgress(1.0)
    }

    /// A host and the port on it that answered a TCP connect (a handshake or a reset).
    private struct AnsweredHost: Sendable {
        let ip: String
        let port: UInt16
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

        await forEachBounded(hostsToProbe, limit: concurrencyLimit, operation: { ip -> AnsweredHost? in
            await Self.probeHost(ip, tracker: tracker, requiredInterfaceType: context.requiredInterfaceType)
        }, onResult: { host in
            scannedCount += 1

            if let host {
                found.append(host)
                // No latency yet: the handshake that found the host was timed under load (#728).
                await accumulator.upsert(DiscoveredDevice(
                    ipAddress: host.ip,
                    hostname: nil,
                    vendor: nil,
                    macAddress: nil,
                    latency: nil,
                    discoveredAt: Date(),
                    source: .local
                ))
            }

            let progress = Double(scannedCount) / Double(max(total, 1))
            await onProgress(progress)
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
        case reachable(port: UInt16)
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
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> AnsweredHost? {
        guard !Task.isCancelled else { return nil }
        let primaryTimeoutMs = await tracker.adaptiveTimeout(base: basePrimaryTimeout)
        let primaryResult = await probePortGroup(
            ip: ip,
            ports: primaryProbePorts,
            timeout: .milliseconds(primaryTimeoutMs),
            maxConcurrentPorts: maxConcurrentPortProbes,
            tracker: tracker,
            requiredInterfaceType: requiredInterfaceType
        )

        switch primaryResult {
        case .reachable(let port):
            return AnsweredHost(ip: ip, port: port)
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
            requiredInterfaceType: requiredInterfaceType
        )

        if case .reachable(let port) = secondaryResult {
            return AnsweredHost(ip: ip, port: port)
        }

        return nil
    }

    private static func probePortGroup(
        ip: String,
        ports: [UInt16],
        timeout: Duration,
        maxConcurrentPorts: Int,
        tracker: RTTTracker,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> ProbeGroupResult {
        guard !ports.isEmpty, !Task.isCancelled else { return .allFailed }

        return await withTaskGroup(of: (UInt16, PortProbeOutcome).self, returning: ProbeGroupResult.self) { group in
            var pending = 0
            var iterator = ports.makeIterator()
            var sawTimeout = false

            while pending < maxConcurrentPorts, let port = iterator.next() {
                pending += 1
                group.addTask {
                    await (port, probePort(ip: ip, port: port, timeout: timeout, requiredInterfaceType: requiredInterfaceType))
                }
            }

            while pending > 0 {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return .allFailed
                }
                guard let (answeredPort, outcome) = await group.next() else { break }
                pending -= 1

                switch outcome {
                case .reachable(let latency), .refused(let latency):
                    await tracker.recordRTT(latency)
                    group.cancelAll()
                    return .reachable(port: answeredPort)
                case .timeout:
                    sawTimeout = true
                case .failed:
                    break
                }

                if let port = iterator.next() {
                    pending += 1
                    group.addTask {
                        await (port, probePort(ip: ip, port: port, timeout: timeout, requiredInterfaceType: requiredInterfaceType))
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

        let result = await withConnectionSlot {
            await connect(ip: ip, port: port, timeout: timeout, requiredInterfaceType: requiredInterfaceType)
        }
        return result ?? .failed
    }

    /// One TCP connect, timed from start to the handshake or the reset.
    private static func connect(
        ip: String,
        port: UInt16,
        timeout: Duration,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> PortProbeOutcome {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return .failed }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(ip), port: nwPort)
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
                // the reset still proves the host is there.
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
}

// MARK: - Latency

extension TCPProbeScanPhase {

    /// Finds a port that answers on devices earlier phases (ARP, Bonjour) listed, which the
    /// probe loop skipped. An answer confirms the device is present; its timing is taken
    /// under load, so it isn't the device's latency.
    private func findAnsweringPorts(
        ips: [String],
        tracker: RTTTracker,
        accumulator: ScanAccumulator,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> [AnsweredHost] {
        let concurrencyLimit = ThermalThrottleMonitor.shared.effectiveLimit(from: maxConcurrentHosts)
        let timedConnect = self.timedConnect
        var found: [AnsweredHost] = []

        await forEachBounded(ips, limit: concurrencyLimit, operation: { ip -> AnsweredHost? in
            let timeoutMs = await tracker.adaptiveTimeout(base: 500)
            return await Self.firstAnsweringPort(
                ip: ip,
                timeout: .milliseconds(timeoutMs),
                requiredInterfaceType: requiredInterfaceType,
                timedConnect: timedConnect
            )
        }, onResult: { host in
            if let host {
                found.append(host)
                await accumulator.confirmPresence(ips: [host.ip])
            }
        })
        return found
    }

    /// Reads each device's latency on the port that answered, a few hosts at a time, and
    /// keeps the lowest of ``latencySampleCount`` readings. Once ``latencyRefinementWindow``
    /// has passed, the devices still waiting get one reading each.
    private func measureLatency(
        of hosts: [AnsweredHost],
        tracker: RTTTracker,
        accumulator: ScanAccumulator,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async {
        let timedConnect = self.timedConnect
        let refineUntil = ContinuousClock.now + latencyRefinementWindow

        // Not reduced under thermal pressure: 4 connections is already far below what
        // discovery keeps in flight, and fewer would stretch the pass past the phase deadline.
        await forEachBounded(hosts, limit: Self.latencyPassConcurrency, operation: { host -> (String, Double?) in
            let timeoutMs = await tracker.adaptiveTimeout(base: 500)
            let readings = ContinuousClock.now < refineUntil ? Self.latencySampleCount : 1
            let lowest = await withConnectionSlot { () async -> Double? in
                var lowest: Double?
                for _ in 0..<readings {
                    // A port that stops answering won't answer the next reading either.
                    guard !Task.isCancelled,
                          let reading = await timedConnect(host.ip, host.port, .milliseconds(timeoutMs), requiredInterfaceType)
                    else { break }
                    lowest = min(lowest ?? reading, reading)
                }
                return lowest
            }
            // `withConnectionSlot` wraps the body's optional in its own (nil: no slot).
            return (host.ip, lowest.flatMap(\.self))
        }, onResult: { ip, latency in
            if let latency {
                await accumulator.setLatency(ip: ip, value: latency, source: .tcpHandshake)
                await tracker.recordRTT(latency)
            }
        })
    }

    /// Ports to try on a known device — ordered by likelihood of being open on LAN devices.
    /// Includes a random high port because most devices will RST on a closed ephemeral port
    /// even when they silently drop packets on well-known ports.
    private static let latencyProbePorts: [UInt16] = [80, 443, 22, UInt16.random(in: 33_000...44_000)]

    /// Tries the latency ports concurrently and returns the first that answers.
    private static func firstAnsweringPort(
        ip: String,
        timeout: Duration,
        requiredInterfaceType: NWInterface.InterfaceType?,
        timedConnect: @escaping TimedConnect
    ) async -> AnsweredHost? {
        guard !Task.isCancelled, let port = await withConnectionSlot({ () async -> UInt16? in
            await withTaskGroup(of: UInt16?.self, returning: UInt16?.self) { group in
                for port in latencyProbePorts {
                    group.addTask {
                        await timedConnect(ip, port, timeout, requiredInterfaceType) == nil ? nil : port
                    }
                }

                for await port in group {
                    if let port {
                        group.cancelAll()
                        return port
                    }
                }
                return nil
            }
        }) else { return nil }
        return port.map { AnsweredHost(ip: ip, port: $0) }
    }

    /// The time of one TCP connect that was answered, by a handshake or a reset.
    private static func connectAndTime(
        ip: String,
        port: UInt16,
        timeout: Duration,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> Double? {
        switch await connect(ip: ip, port: port, timeout: timeout, requiredInterfaceType: requiredInterfaceType) {
        case .reachable(let latency), .refused(let latency):
            latency
        case .timeout, .failed:
            nil
        }
    }
}
