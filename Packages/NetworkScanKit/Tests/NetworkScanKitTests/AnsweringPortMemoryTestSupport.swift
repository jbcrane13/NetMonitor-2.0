import Foundation
import os
@testable import NetworkScanKit

extension AnsweringPortMemory {
    /// One scan in which `ip`, not listed, answered on `port`.
    func remember(_ port: UInt16, connectMs: Double, for ip: String, network: String? = nil) {
        let scan = beginScan(network: network)
        scan.remember(Answer(port: port, connectMs: connectMs), for: ip)
        scan.commit()
    }

    /// The port `ip` answered on most recently.
    func answer(for ip: String, network: String? = nil) -> Answer? {
        answers(for: ip, network: network).first
    }

    /// One scan with time for one turn: asks `ip` down its first turn. `answersOn` is the
    /// one port the device answers on in this scan, nil if it is silent. The ports tried,
    /// and whether the last one answered.
    @discardableResult
    func askOneTurn(_ ip: String, network: String? = nil, probePorts: [UInt16], answersOn: UInt16?) -> (tried: [UInt16], found: Bool) {
        let scan = beginScan(network: network)
        let plan = scan.plan(for: ip, probePorts: probePorts)
        var tried: [UInt16] = []
        for port in plan.turns[0] {
            tried.append(port)
            if port == answersOn { break }
        }
        let found = tried.last == answersOn
        scan.record(plan, connectsMade: tried.count, answer: found ? answersOn.map { Answer(port: $0, connectMs: 5) } : nil)
        scan.commit()
        return (tried, found)
    }
}

extension AnsweringPortMemory.Chance {
    /// The same choices on every run. The list starts at its first device unless
    /// `rotatesList`, so a test can count on which devices a short scan reaches.
    static func seeded(_ seed: UInt64, rotatesList: Bool = false) -> Self {
        let state = OSAllocatedUnfairLock(initialState: seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407)
        return Self { count, draw in
            if draw == .listStart, !rotatesList { return 0 }
            return state.withLock { value in
                value = value &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int((value >> 33) % UInt64(count))
            }
        }
    }
}

/// Fake scans of listed devices with time for one turn per device.
enum OneTurnScan {
    /// Twenty listed devices that never answer.
    static let crowd = (0..<20).map { "10.77.0.\($0 + 1)" }

    /// 15 slots, 10 devices at a time, and 800 ms for the listed devices: a connect that
    /// isn't answered runs to its 500 ms timeout, so a device among the first ten has time
    /// for a second connect in its turn and no device has a second turn.
    static func phase(
        memory: AnsweringPortMemory,
        connect: @escaping @Sendable (String, UInt16) async -> Bool
    ) -> TCPProbeScanPhase {
        TCPProbeScanPhase(
            maxConcurrentHosts: 10,
            timing: .init(discovery: .milliseconds(300), listedDevicePorts: .milliseconds(800)),
            budget: ConnectionBudget(limit: 15, appliesThermalLimit: false),
            answeringPorts: memory
        ) { ip, port, timeout, _ in
            if await connect(ip, port) { return 5 }
            try? await Task.sleep(for: timeout)
            return nil
        }
    }

    /// Runs `phase` on `listed`, all listed by an earlier phase, and on `unlisted` hosts.
    /// The addresses found, sorted.
    @discardableResult
    static func run(
        _ phase: TCPProbeScanPhase,
        listed: [String],
        unlisted: [String] = [],
        network: String? = nil,
        isCurrent: @escaping @Sendable () async -> Bool = { true }
    ) async -> [String] {
        let accumulator = ScanAccumulator()
        for ip in listed {
            await accumulator.upsert(
                DiscoveredDevice(ipAddress: ip, hostname: nil, vendor: nil, macAddress: nil, latency: nil, discoveredAt: Date(), source: .local),
                confirmsPresence: false
            )
        }
        let context = ScanContext(
            hosts: listed + unlisted, subnetFilter: { _ in true }, localIP: nil, requiredInterfaceType: nil,
            networkID: network, isCurrent: isCurrent
        )
        await phase.execute(context: context, accumulator: accumulator) { _ in }
        return await accumulator.snapshot().filter { !$0.isCached && $0.latency == 5 }.map(\.ipAddress).sorted()
    }

    /// One scan in which a device answers where `answers` says.
    static func scan(
        _ listed: [String],
        memory: AnsweringPortMemory,
        network: String? = nil,
        answers: @escaping @Sendable (String, UInt16) -> Bool
    ) async -> [String] {
        await run(phase(memory: memory) { ip, port in answers(ip, port) }, listed: listed, network: network)
    }
}

/// Holds fake connects until it is opened, and counts the ones waiting.
actor ScanGate {
    private var isOpen = false
    private var waiting = 0

    func open() {
        isOpen = true
    }

    func wait() async {
        waiting += 1
        while !isOpen, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// False if `count` connects weren't waiting within five seconds.
    func waitUntilWaiting(_ count: Int) async -> Bool {
        let giveUp = ContinuousClock.now + .seconds(5)
        while waiting < count {
            guard !Task.isCancelled, ContinuousClock.now < giveUp else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}
