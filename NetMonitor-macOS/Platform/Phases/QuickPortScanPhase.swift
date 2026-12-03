import Foundation
import NetMonitorCore
import NetworkScanKit

extension ScanPhaseID {
    // Named "portScan" rather than "quickPortScan" so it doesn't collide, as a substring,
    // with the retired coordinator method `quickPortScan(profileID:portChecker:)` that
    // verification greps for (it must be gone from DeviceDiscoveryCoordinator.swift).
    static let portScan = ScanPhaseID(rawValue: "portScan")
}

/// What one TCP probe of a port found (#548). Only `open` and `refused` are answers: a port that
/// timed out (dropped, or the host went quiet) says nothing about whether it is open.
enum PortProbe: Sendable, Equatable {
    case open
    case refused
    case noAnswer

    /// A yes/no checker read as probes: yes is open, no is refused. Tests and fixtures only.
    static func from(
        _ checker: @escaping @Sendable (_ host: String, _ port: Int, _ timeoutMs: Int32) async -> Bool
    ) -> @Sendable (_ host: String, _ port: Int, _ timeoutMs: Int32) async -> PortProbe {
        { host, port, timeoutMs in await checker(host, port, timeoutMs) ? .open : .refused }
    }

    /// Shared concurrent queue for `probe` so each TCP probe doesn't allocate a
    /// fresh `DispatchQueue`. Concurrent attribute preserves parallel fan-out across
    /// ports/devices (15 ports x N devices were previously running on N*15 disposable
    /// queues per scan). See #203.
    private static let portScanQueue = DispatchQueue(
        label: "com.netmonitor.quickportscan",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Non-blocking TCP connect probe with configurable timeout, counted against the shared
    /// `ConnectionBudget` like every other raw-socket / `NWConnection` probe. `QuickPortScanPhase`'s
    /// default prober. Open when the connection completes, refused when the host answers with a
    /// reset (`ECONNREFUSED`), and no answer otherwise: a timeout, an unreachable host, a local
    /// error, or no slot because the scan was cancelled (#548).
    static func probe(host: String, port: Int, timeoutMs: Int32) async -> PortProbe {
        await withConnectionSlot {
            await withCheckedContinuation { continuation in
                portScanQueue.async {
                    var hints = addrinfo()
                    hints.ai_family = AF_INET
                    hints.ai_socktype = SOCK_STREAM
                    hints.ai_protocol = IPPROTO_TCP

                    var result: UnsafeMutablePointer<addrinfo>?
                    let portString = String(port)
                    let resolveStatus = getaddrinfo(host, portString, &hints, &result)

                    guard resolveStatus == 0, let addrInfo = result else {
                        continuation.resume(returning: .noAnswer)
                        return
                    }
                    defer { freeaddrinfo(result) }

                    let sock = socket(addrInfo.pointee.ai_family, addrInfo.pointee.ai_socktype, addrInfo.pointee.ai_protocol)
                    guard sock >= 0 else {
                        continuation.resume(returning: .noAnswer)
                        return
                    }
                    defer { close(sock) }

                    // Non-blocking. If that fails, a connect would block for the system's TCP timeout
                    // (about 75 s), so the probe gives up as no answer.
                    let flags = fcntl(sock, F_GETFL, 0)
                    guard flags >= 0, fcntl(sock, F_SETFL, flags | O_NONBLOCK) == 0 else {
                        continuation.resume(returning: .noAnswer)
                        return
                    }

                    var connectError: Int32 = 0
                    if connect(sock, addrInfo.pointee.ai_addr, addrInfo.pointee.ai_addrlen) != 0 {
                        connectError = errno
                    }
                    if connectError == EINPROGRESS {
                        var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                        guard poll(&pfd, 1, timeoutMs) > 0 else {
                            continuation.resume(returning: .noAnswer)
                            return
                        }
                        var errorLen = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(sock, SOL_SOCKET, SO_ERROR, &connectError, &errorLen)
                    }
                    switch connectError {
                    case 0: continuation.resume(returning: .open)
                    case ECONNREFUSED: continuation.resume(returning: .refused)
                    default: continuation.resume(returning: .noAnswer)
                    }
                }
            }
        } ?? .noAnswer
    }
}

/// Quick TCP fingerprinting scan over every accumulator entry, writing `openPorts`
/// (E7) and, for each device it finished, `probedPorts` (#548).
///
/// `prober` still runs under `withConnectionSlot` — that happens inside the prober itself (the
/// default is `PortProbe.probe`), unchanged by this phase.
struct QuickPortScanPhase: ScanPhase, Sendable {
    let id: ScanPhaseID = .portScan
    let displayName = "Scanning ports…"
    let weight: Double
    let timeout: Duration?

    /// Fast fingerprinting set, shared with `DeviceTypeInferenceService` so every port a
    /// type rule reads is scanned (#388), plus every port a security-readout rule reads (#454):
    /// a finding needs a measured open port.
    static let commonPorts = DeviceTypeInferenceService.fingerprintPorts
        + SecurityRuleTable.ports.subtracting(DeviceTypeInferenceService.fingerprintPorts).sorted()

    private let prober: @Sendable (_ host: String, _ port: Int, _ timeoutMs: Int32) async -> PortProbe
    /// Matches the retired `quickPortScan`'s device-level sliding-window cap.
    private let maxConcurrentHosts: Int

    init(
        prober: @escaping @Sendable (_ host: String, _ port: Int, _ timeoutMs: Int32) async -> PortProbe,
        weight: Double = 0.09,
        maxConcurrentHosts: Int = 10,
        timeout: Duration? = .seconds(60)
    ) {
        self.prober = prober
        self.weight = weight
        self.maxConcurrentHosts = maxConcurrentHosts
        self.timeout = timeout
    }

    /// A yes/no checker: no reads as refused (`PortProbe.from`). Tests and fixtures.
    init(
        checker: @escaping @Sendable (_ host: String, _ port: Int, _ timeoutMs: Int32) async -> Bool,
        weight: Double = 0.09,
        maxConcurrentHosts: Int = 10,
        timeout: Duration? = .seconds(60)
    ) {
        self.init(prober: PortProbe.from(checker), weight: weight, maxConcurrentHosts: maxConcurrentHosts, timeout: timeout)
    }

    func execute(
        context: ScanContext,
        accumulator: ScanAccumulator,
        onProgress: @Sendable (Double) async -> Void
    ) async {
        guard !Task.isCancelled else { return }
        await onProgress(0.0)

        let devices = await accumulator.snapshot()
        guard !devices.isEmpty else {
            await onProgress(1.0)
            return
        }

        let total = devices.count
        var completed = 0
        let prober = self.prober

        await forEachBounded(devices, limit: maxConcurrentHosts, operation: { device -> (ip: String, open: [Int], probed: [Int])? in
            let ip = device.ipAddress
            var open: [Int] = []
            var probed: [Int] = []
            await withTaskGroup(of: (Int, PortProbe).self) { portGroup in
                for port in Self.commonPorts {
                    portGroup.addTask { await (port, prober(ip, port, 1000)) }
                }
                for await (port, result) in portGroup {
                    // Only an answer (open or refused) says anything about the port (#548).
                    if result != .noAnswer {
                        probed.append(port)
                    }
                    if result == .open {
                        open.append(port)
                    }
                }
            }
            // A probe cut off by the phase deadline is no answer: none of them count (#548).
            guard !Task.isCancelled else { return nil }
            return (ip, open.sorted(), probed.sorted())
        }, onResult: { result in
            completed += 1
            if let result, !result.probed.isEmpty {
                // The saved ports this scan probed and found refused are dropped (#548); a host that
                // gave no TCP answer reports nothing. Only an open port confirms presence.
                await accumulator.upsert(DiscoveredDevice(
                    ipAddress: result.ip,
                    hostname: nil,
                    vendor: nil,
                    macAddress: nil,
                    latency: nil,
                    discoveredAt: Date(),
                    source: .local,
                    openPorts: result.open,
                    probedPorts: result.probed
                ), confirmsPresence: !result.open.isEmpty)
            }
            await onProgress(Double(completed) / Double(max(total, 1)))
        })

        await onProgress(1.0)
    }
}
