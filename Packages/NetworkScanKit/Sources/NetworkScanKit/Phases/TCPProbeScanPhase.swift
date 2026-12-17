import Foundation
import Network
import os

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

    /// How the phase splits its 60 s (#728):
    ///
    ///     0 s ── probe unknown hosts ── 30 s
    ///            then ports of listed devices: until 30 s, and at least 5 s ── 36 s at most
    ///                                                        latency pass ──── 60 s
    ///
    /// The two discovery steps run one after the other, as on main, because they draw on the
    /// same connection slots: side by side, each listed device asked is an unknown host not
    /// probed. A connect in flight when its step ends may finish (at most 1 s each), so the
    /// latency pass has at least 23 s, and 29 s when the listed devices needed no extra time.
    struct Timing: Sendable {
        /// The whole phase. The engine's default (30 s) fits discovery alone, so the phase
        /// asks for 30 s more.
        var phase: Duration = .seconds(60)

        /// Discovery starts no new connection to an unknown host after this, as on main,
        /// where the engine cut the phase at 30 s.
        var discovery: Duration = .seconds(30)

        /// Devices other phases listed are asked for a port once the probing ends, until
        /// ``discovery`` is up, as on main. Unlike main, they get at least this long, so
        /// probing that runs to its deadline no longer leaves them unasked. A device not
        /// reached by then stays cached with no TCP latency this scan.
        var listedDevicePorts: Duration = .seconds(5)

        /// How long the latency pass takes ``latencySampleCount`` readings per device. After
        /// that each remaining device gets one reading, so a slow network costs the later
        /// devices precision, not their latency.
        var latencyRefinement: Duration = .seconds(10)
    }

    let timing: Timing

    /// How long a connect already in flight when its step ends can still take: the ceiling
    /// of the adaptive timeout.
    private static let connectTail: Duration = .seconds(1)

    /// The latency pass waits this many times the connect that found a device, up to the
    /// adaptive timeout's own ceiling (ms).
    private static let latencyTimeoutHeadroom = 2.0
    private static let latencyTimeoutCeiling = 1000.0

    /// The connection slots every step draws on. Tests pass their own.
    private let budget: ConnectionBudget

    public var timeout: Duration? { timing.phase }

    /// The port each address last answered on and its place in the port rotation.
    private let answeringPorts: AnsweringPortMemory

    public init(maxConcurrentHosts: Int = 40) {
        self.init(maxConcurrentHosts: maxConcurrentHosts, answeringPorts: .shared, timedConnect: Self.connectAndTime)
    }

    /// Test seam: replaces the timed connect every step uses (finding an answering port and
    /// reading latency), and lets a test shorten the phase's timing. A phase built here
    /// remembers nothing from other phases' scans unless it is given their memory.
    init(
        maxConcurrentHosts: Int = 40,
        timing: Timing = Timing(),
        budget: ConnectionBudget = .shared,
        answeringPorts: AnsweringPortMemory = AnsweringPortMemory(),
        timedConnect: @escaping TimedConnect
    ) {
        self.maxConcurrentHosts = maxConcurrentHosts
        self.timing = timing
        self.budget = budget
        self.answeringPorts = answeringPorts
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

        let discoveryEnd = ContinuousClock.now + timing.discovery
        let interface = context.requiredInterfaceType
        var answered: [AnsweredHost] = []
        if !hostsToProbe.isEmpty {
            answered = await probeUnknownHosts(
                hostsToProbe,
                knownCount: knownIPs.count,
                discovery: Discovery(deadline: discoveryEnd, budget: budget, tracker: tracker, requiredInterfaceType: interface),
                accumulator: accumulator,
                onProgress: onProgress
            )
        }
        await onProgress(Self.probingShare)

        // Devices other phases listed (ARP and Bonjour before this one; SSDP and UniFi while
        // the probing ran) need a port and a latency, or they would stay cached (#378). They
        // are asked after the probing, not beside it: both draw on the same connection slots.
        guard !Task.isCancelled else { return }
        let probed = Set(answered.map(\.ip))
        let listed = await accumulator.ipsWithoutLatency().filter { !probed.contains($0) }
        if !listed.isEmpty {
            // Counted from the discovery mark when the probing overran it, so nothing before
            // this step can push it into the latency pass's time.
            let probingEnded = min(ContinuousClock.now, discoveryEnd + Self.connectTail)
            let deadline = max(discoveryEnd, probingEnded + timing.listedDevicePorts)
            answered += await findAnsweringPorts(
                ips: listed,
                discovery: Discovery(deadline: deadline, budget: budget, tracker: tracker, requiredInterfaceType: interface),
                accumulator: accumulator,
                onProgress: onProgress
            )
        }
        guard !Task.isCancelled else { return }
        await onProgress(Self.discoveryShare)

        // The steps above run many connections at once, so their timings include the
        // app's own queueing. Read latency again with few connections in flight (#728).
        guard !Task.isCancelled else { return }
        if !answered.isEmpty {
            await measureLatency(
                of: answered,
                tracker: tracker,
                accumulator: accumulator,
                requiredInterfaceType: context.requiredInterfaceType,
                onProgress: onProgress
            )
        }

        await onProgress(1.0)
    }

    /// A host and the port on it that answered a TCP connect (a handshake or a reset).
    private struct AnsweredHost: Sendable {
        let ip: String
        let port: UInt16
        /// How long that connect took. Taken under load, so never published as the device's
        /// latency; it sets how long the latency pass waits for this device.
        let connectMs: Double
    }

    /// The phase's progress when the probing ends and when the listed devices have been
    /// asked. The latency pass has the rest, so the phase reaches 100% only when it is done.
    private static let probingShare = 0.5
    private static let discoveryShare = 0.7

    /// One step's part of the phase's progress. Reports only whole percents, so a slow
    /// progress callback is paid at most a hundred times, not once per host.
    private struct StepProgress {
        let range: ClosedRange<Double>
        let total: Int
        private var done = 0
        private var reported: Double

        init(_ range: ClosedRange<Double>, total: Int) {
            self.range = range
            self.total = max(total, 1)
            reported = range.lowerBound
        }

        /// Counts one more item; returns the progress to report if it moved a whole percent.
        mutating func advance() -> Double? {
            done += 1
            let fraction = Double(min(done, total)) / Double(total)
            let value = ((range.lowerBound + (range.upperBound - range.lowerBound) * fraction) * 100).rounded(.down) / 100
            guard value > reported else { return nil }
            reported = value
            return value
        }
    }

    /// What a discovery step needs: when to stop starting connections, the slots it draws
    /// on, the RTTs seen so far, and the interface to probe on.
    private struct Discovery: Sendable {
        let deadline: ContinuousClock.Instant
        let budget: ConnectionBudget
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
        let concurrencyLimit = budget.throttled(maxConcurrentHosts)
        var scannedCount = 0
        var progress = StepProgress(0...Self.probingShare, total: total)
        var found: [AnsweredHost] = []
        let started = ContinuousClock.now
        let timedConnect = self.timedConnect

        // No host is started after the deadline: on a large subnet, even starting and
        // dropping each one would run into the latency pass's time.
        let hostsInTime = hostsToProbe.lazy.prefix { _ in ContinuousClock.now < discovery.deadline }
        await forEachBounded(hostsInTime, limit: concurrencyLimit, operation: { ip -> AnsweredHost? in
            await Self.probeHost(ip, discovery: discovery, timedConnect: timedConnect)
        }, onResult: { host in
            scannedCount += 1

            if let host {
                found.append(host)
                answeringPorts.remember(host.port, connectMs: host.connectMs, for: host.ip)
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

            if let value = progress.advance() {
                await onProgress(value)
            }
        })

        // Counts only, no addresses: how much this step adds over ARP and Bonjour (#380).
        let elapsedMs = Int((ContinuousClock.now - started) / .milliseconds(1))
        logger.notice(
            "TCP probe: \(found.count, privacy: .public) new of \(scannedCount, privacy: .public) probed (\(knownCount, privacy: .public) already known) in \(elapsedMs, privacy: .public) ms"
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
            let answer = await probePortGroup(
                ip: ip,
                ports: ports,
                timeout: .milliseconds(timeoutMs),
                discovery: discovery,
                timedConnect: timedConnect
            )
            if let answer {
                return answer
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
    ) async -> AnsweredHost? {
        let deadline = discovery.deadline
        return await withTaskGroup(of: (UInt16, Double?).self, returning: AnsweredHost?.self) { group in
            var pending = 0
            var iterator = ports.makeIterator()

            func addProbe(_ port: UInt16) {
                pending += 1
                group.addTask {
                    guard !Task.isCancelled else { return (port, nil) }
                    let latency = await withConnectionSlot(budget: discovery.budget, until: deadline) { () async -> Double? in
                        // A slot handed over just as the wait ran out.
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
                    return AnsweredHost(ip: ip, port: port, connectMs: latency)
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
        accumulator: ScanAccumulator,
        onProgress: @Sendable (Double) async -> Void
    ) async -> [AnsweredHost] {
        let concurrencyLimit = budget.throttled(maxConcurrentHosts)
        let timedConnect = self.timedConnect
        let answeringPorts = self.answeringPorts
        var found: [AnsweredHost] = []
        var answered: Set<String> = []
        // What each device was first asked with. Fast answers from other devices bring the
        // network's timeout down; a slow device's later ports must not get less time than
        // its first did.
        var firstTimeoutMs: [String: Double] = [:]
        // Connects actually made to each device, which is what moves its rotation on.
        var connectsMade: [String: Int] = [:]
        let plans = ips.enumerated().map { index, ip in
            ListedDevicePlan(ip: ip, listIndex: index, schedule: answeringPorts.schedule(for: ip))
        }
        var remaining = plans
        var progress = StepProgress(Self.probingShare...Self.discoveryShare, total: plans.reduce(0) { $0 + $1.ports.count })

        // One port at a time across every device, not every port on one device: a silent
        // device then costs one connect before the next device gets its first, and a
        // refusal is an answer, so any port finds a device that isn't dropping packets.
        // A device that answers on one port only is found on the round that reaches that
        // port. With too many silent devices for a second round, that is the scan on which
        // its first port is the right one: within four scans that ask it, and then on the
        // remembered port.
        for round in 0...Self.latencyProbePorts.count {
            remaining = remaining.filter { $0.ports.count > round && !answered.contains($0.ip) }
            guard !remaining.isEmpty, !Task.isCancelled, ContinuousClock.now < discovery.deadline else { break }
            let floors = firstTimeoutMs
            // As in the probe loop: no device is started after the deadline.
            let devicesInTime = remaining.lazy.prefix { _ in ContinuousClock.now < discovery.deadline }
            await forEachBounded(devicesInTime, limit: concurrencyLimit, operation: { plan -> (String, Double, ListedAnswer) in
                let adaptive = await discovery.tracker.adaptiveTimeout(base: 500)
                let timeoutMs = max(adaptive, floors[plan.ip] ?? 0)
                let port = plan.ports[round]
                let answer = await Self.answer(
                    from: plan.ip,
                    port: port,
                    timeout: .milliseconds(port == plan.knownPort ? max(timeoutMs, plan.knownMs) : timeoutMs),
                    discovery: discovery,
                    timedConnect: timedConnect
                )
                return (plan.ip, timeoutMs, answer)
            }, onResult: { ip, timeoutMs, answer in
                if firstTimeoutMs[ip] == nil {
                    firstTimeoutMs[ip] = timeoutMs
                }
                if answer.connected {
                    connectsMade[ip, default: 0] += 1
                }
                if let host = answer.host {
                    found.append(host)
                    answered.insert(ip)
                    answeringPorts.remember(host.port, connectMs: host.connectMs, for: ip)
                    await accumulator.confirmPresence(ips: [ip])
                    // Taken under load, so not the device's latency; it does show how long this
                    // network takes to answer, which sets the next device's timeout.
                    await discovery.tracker.recordRTT(host.connectMs)
                }
                if let value = progress.advance() {
                    await onProgress(value)
                }
            })
        }
        // A cancelled scan's connects were cut short; they say nothing about the devices.
        guard !Task.isCancelled else { return found }
        for plan in plans where !answered.contains(plan.ip) {
            guard let made = connectsMade[plan.ip], made > 0 else { continue }
            answeringPorts.recordUnanswered(plan.ip, nextPort: plan.nextPort(afterConnects: made), anotherDeviceAnswered: !answered.isEmpty)
        }
        return found
    }

    /// Reads each device's latency on the port that answered, a few hosts at a time, and
    /// keeps the lowest of ``latencySampleCount`` readings. Once ``Timing/latencyRefinement``
    /// has passed, the devices still waiting get one reading each.
    private func measureLatency(
        of hosts: [AnsweredHost],
        tracker: RTTTracker,
        accumulator: ScanAccumulator,
        requiredInterfaceType: NWInterface.InterfaceType?,
        onProgress: @Sendable (Double) async -> Void
    ) async {
        let timedConnect = self.timedConnect
        let budget = self.budget
        var progress = StepProgress(Self.discoveryShare...1, total: hosts.count * Self.latencySampleCount)
        let refineUntil = ContinuousClock.now + timing.latencyRefinement

        // Not reduced under thermal pressure: this is already far below what discovery
        // keeps in flight, and fewer would stretch the pass past the phase deadline. The
        // caller's host limit still holds.
        let concurrency = min(Self.latencyPassConcurrency(deviceCount: hosts.count), maxConcurrentHosts)
        var lowest: [String: Double] = [:]

        // Every device gets one reading before any gets a second: on a slow network the
        // extra readings of the early devices would otherwise use the time the late ones
        // need for their first. The extra readings start only while the refinement lasts,
        // and go first to devices that have no reading yet: one missed connect doesn't
        // show that a port has stopped answering.
        for round in 0..<Self.latencySampleCount {
            guard !Task.isCancelled else { break }
            let unread = hosts.filter { lowest[$0.ip] == nil }
            let remaining = round == 0 ? hosts : unread + hosts.filter { lowest[$0.ip] != nil }
            let hostsInTime = remaining.lazy.prefix { _ in round == 0 || ContinuousClock.now < refineUntil }
            await forEachBounded(hostsInTime, limit: concurrency, operation: { host -> (String, Double?) in
                // The network's timeout can end up far below what this device needs: fast
                // devices pull it down to 100 ms. The connect that found the device shows how
                // long it takes, so it gets twice that, up to the 1 s ceiling.
                let adaptive = await tracker.adaptiveTimeout(base: 500)
                let timeoutMs = min(Self.latencyTimeoutCeiling, max(adaptive, host.connectMs * Self.latencyTimeoutHeadroom))
                // A first reading waits for a slot as long as the phase lasts. A further one
                // gives up when the refinement ends, and is not made on a slot that comes later.
                let lastStart = round == 0 ? ContinuousClock.Instant.now + .seconds(3600) : refineUntil
                let reading = await withConnectionSlot(budget: budget, until: lastStart) { () async -> Double? in
                    guard !Task.isCancelled, ContinuousClock.now < lastStart else { return nil }
                    return await timedConnect(host.ip, host.port, .milliseconds(timeoutMs), requiredInterfaceType)
                }
                // `withConnectionSlot` wraps the body's optional in its own (nil: no slot).
                return (host.ip, reading.flatMap(\.self))
            }, onResult: { ip, reading in
                if let reading {
                    if let earlier = lowest[ip] {
                        if reading < earlier {
                            lowest[ip] = reading
                            await accumulator.lowerLatency(ip: ip, to: reading, source: .tcpHandshake)
                        }
                    } else {
                        // Published at once, so a scan cut short keeps it.
                        lowest[ip] = reading
                        await accumulator.setLatency(ip: ip, value: reading, source: .tcpHandshake)
                    }
                    await tracker.recordRTT(reading)
                }
                if let value = progress.advance() {
                    await onProgress(value)
                }
            })
        }
    }

    /// Ports to try on a known device — ordered by likelihood of being open on LAN devices.
    /// Includes a random high port because most devices will RST on a closed ephemeral port
    /// even when they silently drop packets on well-known ports.
    private static let latencyProbePorts: [UInt16] = [80, 443, 22, UInt16.random(in: 33_000...44_000)]

    /// One listed device's ports for this scan, in the order to ask them.
    private struct ListedDevicePlan: Sendable {
        let ip: String
        let ports: [UInt16]
        /// The port the device last answered on, if it is remembered.
        let knownPort: UInt16?
        /// The least time to give `knownPort`: fast answers from other devices bring the
        /// network's timeout down, and a device that took 300 ms last scan needs more.
        let knownMs: Double
        /// `ports` without `knownPort`: the rotation, from this device's place in it.
        private let rotation: [UInt16]

        init(ip: String, listIndex: Int, schedule: AnsweringPortMemory.Schedule) {
            let probePorts = TCPProbeScanPhase.latencyProbePorts
            // A device never asked before starts by its place in the list, so one scan's
            // first tries are spread over the ports. After that the place is its own.
            let start = schedule.nextPort ?? listIndex
            let known = schedule.answer
            self.ip = ip
            knownPort = known?.port
            knownMs = known.map { min(TCPProbeScanPhase.latencyTimeoutCeiling, $0.connectMs * TCPProbeScanPhase.latencyTimeoutHeadroom) } ?? 0
            rotation = probePorts.indices.map { probePorts[(start + $0) % probePorts.count] }.filter { $0 != known?.port }
            if let known {
                ports = schedule.rotationFirst ? [rotation[0], known.port] + rotation.dropFirst() : [known.port] + rotation
            } else {
                ports = rotation
            }
        }

        /// Where the rotation is after the first `made` of `ports` got a connect.
        func nextPort(afterConnects made: Int) -> Int {
            let rotationTried = ports.prefix(made).filter { $0 != knownPort }.count
            let next = rotation[rotationTried % rotation.count]
            return TCPProbeScanPhase.latencyProbePorts.firstIndex(of: next) ?? 0
        }
    }

    /// The result of asking a listed device on one port.
    private struct ListedAnswer: Sendable {
        /// A connect was made: there was a slot and time left.
        let connected: Bool
        let host: AnsweredHost?
    }

    /// One connect to `port` on a listed device, on its own connection slot: the budget
    /// counts connects in flight, and four on one slot ran 160 of them on 60 slots.
    private static func answer(
        from ip: String,
        port: UInt16,
        timeout: Duration,
        discovery: Discovery,
        timedConnect: @escaping TimedConnect
    ) async -> ListedAnswer {
        let deadline = discovery.deadline
        let result = await withConnectionSlot(budget: discovery.budget, until: deadline) { () async -> ListedAnswer in
            // A slot handed over just as the wait ran out, or after the scan was cancelled.
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return ListedAnswer(connected: false, host: nil) }
            let connectMs = await timedConnect(ip, port, timeout, discovery.requiredInterfaceType)
            return ListedAnswer(connected: true, host: connectMs.map { AnsweredHost(ip: ip, port: port, connectMs: $0) })
        }
        return result ?? ListedAnswer(connected: false, host: nil)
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
