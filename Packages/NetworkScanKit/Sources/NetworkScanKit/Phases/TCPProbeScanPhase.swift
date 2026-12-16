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
    /// connection waits behind the others in flight, so the latency pass keeps this low (#728):
    /// 4 for up to 128 devices, one more per 32 devices after that, and never above 16.
    /// Measured on loopback, a reading gains about 1 ms at 4 in flight, 2 ms at 8, 3-4 ms at
    /// 16 and 9 ms at 32.
    static func latencyPassConcurrency(deviceCount: Int) -> Int {
        min(16, max(4, (deviceCount + 31) / 32))
    }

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

    /// How the phase splits its 60 s (#728). Each step has its own share, so none can use
    /// up another's:
    ///
    ///     0 s ── probe unknown hosts ──────────────────────── 30 s
    ///     0 s ── ports of listed devices ── 10 s                │ ports of devices listed
    ///                                                           │ meanwhile ── 35 s
    ///                                             latency pass ─┴────────────── 60 s
    ///
    /// A connect already in flight when its step ends may finish (at most 1 s), so the
    /// latency pass has at least 23 s, and 29 s when nothing was listed late.
    struct Timing: Sendable {
        /// The whole phase. The engine's default (30 s) fits discovery alone, so the phase
        /// asks for 30 s more.
        var phase: Duration = .seconds(60)

        /// Probing unknown hosts starts no new connection after this, as on main, where the
        /// engine cut the phase at 30 s.
        var discovery: Duration = .seconds(30)

        /// Finding a port on the devices earlier phases listed runs alongside the probing
        /// and starts no new connection after this. Both share the connection budget. Of
        /// devices that never answer (0.5 s each), 10 s reaches 800 when no host is being
        /// probed and about 270 while the probing runs; under critical thermal pressure,
        /// 200 and about 70. A device it doesn't reach keeps no TCP latency this scan.
        var listedDevicePorts: Duration = .seconds(10)

        /// Devices another phase listed while the probing ran are asked once it ends, for
        /// at most this long.
        var lateListedDevicePorts: Duration = .seconds(5)

        /// How long the latency pass takes ``latencySampleCount`` readings per device. After
        /// that each remaining device gets one reading, so a slow network costs the later
        /// devices precision, not their latency.
        var latencyRefinement: Duration = .seconds(10)
    }

    let timing: Timing

    public var timeout: Duration? { timing.phase }

    public init(maxConcurrentHosts: Int = 40) {
        self.init(maxConcurrentHosts: maxConcurrentHosts, timedConnect: Self.connectAndTime)
    }

    /// Test seam: replaces the timed connect every step uses (finding an answering port and
    /// reading latency), and lets a test shorten the phase's timing.
    init(
        maxConcurrentHosts: Int = 40,
        timing: Timing = Timing(),
        timedConnect: @escaping TimedConnect
    ) {
        self.maxConcurrentHosts = maxConcurrentHosts
        self.timing = timing
        self.timedConnect = timedConnect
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

        // Shared so later timeouts adapt to RTTs the earlier steps measured.
        let tracker = RTTTracker()

        // Devices earlier phases listed (ARP, Bonjour) need a port and a latency, or they
        // would stay cached (#378). They are asked alongside the probe loop, each on its own
        // deadline: neither can use up the other's time.
        let started = ContinuousClock.now
        let interface = context.requiredInterfaceType
        let listed = await accumulator.ipsWithoutLatency()
        async let listedPorts = findAnsweringPorts(
            ips: listed,
            discovery: Discovery(deadline: started + timing.listedDevicePorts, tracker: tracker, requiredInterfaceType: interface),
            accumulator: accumulator
        )

        var answered: [AnsweredHost] = []
        if !hostsToProbe.isEmpty {
            answered = await probeUnknownHosts(
                hostsToProbe,
                knownCount: knownIPs.count,
                discovery: Discovery(deadline: started + timing.discovery, tracker: tracker, requiredInterfaceType: interface),
                accumulator: accumulator,
                onProgress: onProgress
            )
        }
        answered += await listedPorts

        // Devices another phase (SSDP, UniFi) listed while the probe loop ran. Their window
        // starts now, so a probe loop that ran to its deadline hasn't spent it.
        guard !Task.isCancelled else { return }
        let asked = Set(listed).union(answered.map(\.ip))
        let listedLate = await accumulator.ipsWithoutLatency().filter { !asked.contains($0) }
        if !listedLate.isEmpty {
            let deadline = ContinuousClock.now + timing.lateListedDevicePorts
            answered += await findAnsweringPorts(
                ips: listedLate,
                discovery: Discovery(deadline: deadline, tracker: tracker, requiredInterfaceType: interface),
                accumulator: accumulator
            )
        }

        // The steps above run many connections at once, so their timings include the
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

    /// What a discovery step needs: when to stop starting connections, the RTTs seen so
    /// far, and the interface to probe on.
    private struct Discovery: Sendable {
        let deadline: ContinuousClock.Instant
        let tracker: RTTTracker
        let requiredInterfaceType: NWInterface.InterfaceType?
    }

    private func probeUnknownHosts(
        _ hostsToProbe: [String],
        knownCount: Int,
        discovery: Discovery,
        accumulator: ScanAccumulator,
        onProgress: @Sendable (Double) async -> Void
    ) async -> [AnsweredHost] {
        let total = hostsToProbe.count
        let concurrencyLimit = ThermalThrottleMonitor.shared.effectiveLimit(from: maxConcurrentHosts)
        var scannedCount = 0
        var found: [AnsweredHost] = []
        let started = ContinuousClock.now
        let timedConnect = self.timedConnect

        await forEachBounded(hostsToProbe, limit: concurrencyLimit, operation: { ip -> AnsweredHost? in
            await Self.probeHost(ip, discovery: discovery, timedConnect: timedConnect)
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
        discovery: Discovery,
        timedConnect: @escaping TimedConnect
    ) async -> AnsweredHost? {
        for (ports, baseTimeout) in [(primaryProbePorts, basePrimaryTimeout), (secondaryProbePorts, baseSecondaryTimeout)] {
            guard !Task.isCancelled else { return nil }
            let timeoutMs = await discovery.tracker.adaptiveTimeout(base: baseTimeout)
            let port = await probePortGroup(
                ip: ip,
                ports: ports,
                timeout: .milliseconds(timeoutMs),
                discovery: discovery,
                timedConnect: timedConnect
            )
            if let port {
                return AnsweredHost(ip: ip, port: port)
            }
        }
        return nil
    }

    /// Probes `ports` on one host, ``maxConcurrentPortProbes`` at a time, and returns the
    /// first that answers. No probe starts after the discovery deadline; the ones in flight
    /// finish.
    private static func probePortGroup(
        ip: String,
        ports: [UInt16],
        timeout: Duration,
        discovery: Discovery,
        timedConnect: @escaping TimedConnect
    ) async -> UInt16? {
        let deadline = discovery.deadline
        return await withTaskGroup(of: (UInt16, Double?).self, returning: UInt16?.self) { group in
            var pending = 0
            var iterator = ports.makeIterator()

            func addProbe(_ port: UInt16) {
                pending += 1
                group.addTask {
                    guard !Task.isCancelled else { return (port, nil) }
                    let latency = await withConnectionSlot { () async -> Double? in
                        // The wait for a slot can outlast the deadline.
                        guard ContinuousClock.now < deadline else { return nil }
                        return await timedConnect(ip, port, timeout, discovery.requiredInterfaceType)
                    }
                    // `withConnectionSlot` wraps the body's optional in its own (nil: no slot).
                    return (port, latency.flatMap(\.self))
                }
            }

            while pending < maxConcurrentPortProbes, ContinuousClock.now < deadline, let port = iterator.next() {
                addProbe(port)
            }

            while pending > 0 {
                guard !Task.isCancelled, let (port, latency) = await group.next() else { break }
                pending -= 1

                if let latency {
                    await discovery.tracker.recordRTT(latency)
                    group.cancelAll()
                    return port
                }
                if ContinuousClock.now < deadline, let port = iterator.next() {
                    addProbe(port)
                }
            }

            group.cancelAll()
            return nil
        }
    }

    /// One TCP connect, timed from start to the handshake or the reset.
    static func connect(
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
        discovery: Discovery,
        accumulator: ScanAccumulator
    ) async -> [AnsweredHost] {
        let concurrencyLimit = ThermalThrottleMonitor.shared.effectiveLimit(from: maxConcurrentHosts)
        let timedConnect = self.timedConnect
        var found: [AnsweredHost] = []

        await forEachBounded(ips, limit: concurrencyLimit, operation: { ip -> AnsweredHost? in
            guard ContinuousClock.now < discovery.deadline else { return nil }
            let timeoutMs = await discovery.tracker.adaptiveTimeout(base: 500)
            return await Self.firstAnsweringPort(
                ip: ip,
                timeout: .milliseconds(timeoutMs),
                discovery: discovery,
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
    /// keeps the lowest of ``latencySampleCount`` readings. Once ``Timing/latencyRefinement``
    /// has passed, the devices still waiting get one reading each.
    private func measureLatency(
        of hosts: [AnsweredHost],
        tracker: RTTTracker,
        accumulator: ScanAccumulator,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async {
        let timedConnect = self.timedConnect
        let refineUntil = ContinuousClock.now + timing.latencyRefinement

        // Not reduced under thermal pressure: this is already far below what discovery
        // keeps in flight, and fewer would stretch the pass past the phase deadline.
        let concurrency = Self.latencyPassConcurrency(deviceCount: hosts.count)
        await forEachBounded(hosts, limit: concurrency, operation: { host -> (String, Double?) in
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
        discovery: Discovery,
        timedConnect: @escaping TimedConnect
    ) async -> AnsweredHost? {
        guard !Task.isCancelled, let port = await withConnectionSlot({ () async -> UInt16? in
            // The wait for a slot can outlast the deadline.
            guard ContinuousClock.now < discovery.deadline else { return nil }
            return await withTaskGroup(of: UInt16?.self, returning: UInt16?.self) { group in
                for port in latencyProbePorts {
                    group.addTask {
                        await timedConnect(ip, port, timeout, discovery.requiredInterfaceType) == nil ? nil : port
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
