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

    /// Measures one known device's latency by TCP connect; `nil` when nothing answered.
    typealias LatencyProbe = @Sendable (_ ip: String, _ timeout: Duration, _ interface: NWInterface.InterfaceType?) async -> Double?

    private let latencyProbe: LatencyProbe

    public init(maxConcurrentHosts: Int = 40) {
        self.init(maxConcurrentHosts: maxConcurrentHosts, latencyProbe: Self.quickLatencyProbe)
    }

    /// Test seam: replaces the network latency probe used for already-known devices.
    init(maxConcurrentHosts: Int = 40, latencyProbe: @escaping LatencyProbe) {
        self.maxConcurrentHosts = maxConcurrentHosts
        self.latencyProbe = latencyProbe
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
        if !hostsToProbe.isEmpty {
            await probeUnknownHosts(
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
        if !ipsNeedingLatency.isEmpty {
            await enrichLatency(
                ips: ipsNeedingLatency,
                tracker: tracker,
                accumulator: accumulator,
                requiredInterfaceType: context.requiredInterfaceType
            )
        }

        await onProgress(1.0)
    }

    private func probeUnknownHosts(
        _ hostsToProbe: [String],
        knownCount: Int,
        tracker: RTTTracker,
        context: ScanContext,
        accumulator: ScanAccumulator,
        onProgress: @Sendable (Double) async -> Void
    ) async {
        let total = hostsToProbe.count
        let concurrencyLimit = ThermalThrottleMonitor.shared.effectiveLimit(from: maxConcurrentHosts)
        var scannedCount = 0
        var foundOnlyByProbe = 0
        let started = ContinuousClock.now

        await forEachBounded(hostsToProbe, limit: concurrencyLimit, operation: { ip in
            await Self.probeHost(ip, tracker: tracker, requiredInterfaceType: context.requiredInterfaceType)
        }, onResult: { device in
            scannedCount += 1

            if let device {
                foundOnlyByProbe += 1
                await accumulator.upsert(device)
            }

            let progress = Double(scannedCount) / Double(max(total, 1))
            await onProgress(progress)
        })

        // Counts only, no addresses: how much this step adds over ARP and Bonjour (#380).
        let elapsedMs = Int((ContinuousClock.now - started) / .milliseconds(1))
        logger.notice(
            "TCP probe: \(foundOnlyByProbe, privacy: .public) new of \(total, privacy: .public) probed (\(knownCount, privacy: .public) already known) in \(elapsedMs, privacy: .public) ms"
        )
    }

    // MARK: - Probe logic

    /// Result of probing a group of ports on a single host.
    private enum ProbeGroupResult {
        case reachable(latency: Double)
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
    ) async -> DiscoveredDevice? {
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
        case .reachable(let latency):
            return DiscoveredDevice(ipAddress: ip, latency: latency, discoveredAt: Date())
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

        if case .reachable(let latency) = secondaryResult {
            return DiscoveredDevice(ipAddress: ip, latency: latency, discoveredAt: Date())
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

        return await withTaskGroup(of: PortProbeOutcome.self, returning: ProbeGroupResult.self) { group in
            var pending = 0
            var iterator = ports.makeIterator()
            var sawTimeout = false

            while pending < maxConcurrentPorts, let port = iterator.next() {
                pending += 1
                group.addTask {
                    await probePort(ip: ip, port: port, timeout: timeout, requiredInterfaceType: requiredInterfaceType)
                }
            }

            while pending > 0 {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return .allFailed
                }
                guard let result = await group.next() else { break }
                pending -= 1

                switch result {
                case .reachable(let latency):
                    await tracker.recordRTT(latency)
                    group.cancelAll()
                    return .reachable(latency: latency)
                case .refused(let latency):
                    await tracker.recordRTT(latency)
                    group.cancelAll()
                    return .reachable(latency: latency)
                case .timeout:
                    sawTimeout = true
                case .failed:
                    break
                }

                if let port = iterator.next() {
                    pending += 1
                    group.addTask {
                        await probePort(ip: ip, port: port, timeout: timeout, requiredInterfaceType: requiredInterfaceType)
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

    // MARK: - Latency enrichment

    /// Quick single-port probes to measure latency for already-discovered devices
    /// that were found by ARP/Bonjour and skipped during the main probe loop.
    private func enrichLatency(
        ips: [String],
        tracker: RTTTracker,
        accumulator: ScanAccumulator,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async {
        let concurrencyLimit = ThermalThrottleMonitor.shared.effectiveLimit(from: maxConcurrentHosts)

        await forEachBounded(ips, limit: concurrencyLimit, operation: { ip -> (String, Double?) in
            let timeoutMs = await tracker.adaptiveTimeout(base: 500)
            let latency = await latencyProbe(ip, .milliseconds(timeoutMs), requiredInterfaceType)
            return (ip, latency)
        }, onResult: { ip, latency in
            if let latency {
                await accumulator.setLatency(ip: ip, value: latency, source: .tcpHandshake)
                await tracker.recordRTT(latency)
            }
        })
    }

    /// Ports to try for latency enrichment — ordered by likelihood of being open on LAN devices.
    /// Includes a random high port because most devices will RST on a closed ephemeral port
    /// even when they silently drop packets on well-known ports.
    private static let latencyProbePorts: [NWEndpoint.Port] = {
        let highPort = UInt16.random(in: 33_000...44_000)
        return [.http, .https, .ssh, NWEndpoint.Port(integerLiteral: highPort)]
    }()

    /// Multi-port TCP connect for latency measurement — tries common ports concurrently,
    /// returns as soon as any responds.
    private static func quickLatencyProbe(
        ip: String,
        timeout: Duration,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> Double? {
        guard !Task.isCancelled, let latency = await withConnectionSlot({ () async -> Double? in
            let host = NWEndpoint.Host(ip)

            return await withTaskGroup(of: Double?.self, returning: Double?.self) { group in
                for port in latencyProbePorts {
                    group.addTask {
                        await singlePortLatencyProbe(
                            host: host,
                            port: port,
                            timeout: timeout,
                            requiredInterfaceType: requiredInterfaceType
                        )
                    }
                }

                // Return the first successful measurement
                for await result in group {
                    if let latency = result {
                        group.cancelAll()
                        return latency
                    }
                }
                return nil
            }
        }) else { return nil }
        return latency
    }

    /// Single-port TCP connect for latency measurement.
    private static func singlePortLatencyProbe(
        host: NWEndpoint.Host,
        port: NWEndpoint.Port,
        timeout: Duration,
        requiredInterfaceType: NWInterface.InterfaceType?
    ) async -> Double? {
        let endpoint = NWEndpoint.hostPort(host: host, port: port)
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
