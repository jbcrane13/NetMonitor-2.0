import os

/// What the TCP probe keeps about each listed address between scans (#728): the port it
/// last answered a connect on, and which port to ask it on next.
///
/// The probe asks a listed device on one port at a time, and a scan with many silent
/// devices has time for one port each. So each address has its own place in the port
/// rotation, moved on only by connects actually made to it, and a device that answered
/// is asked on that port first, with the time that answer took.
///
/// **Scope.** Entries are kept per network and address, where the network is whatever
/// ``ScanContext/networkID`` the scan was given. Scans given no network share one set of
/// entries by address alone, and there an address that answers on different ports on two
/// networks scanned in turn can go unfound on one of them.
///
/// **A remembered port that stops answering** is never dropped for missing, only replaced
/// when another port answers. It stays first for two scans that ask the address and get no
/// answer; after that it takes turns with the rotation: remembered, remembered, rotation,
/// remembered, rotation, and so on. So in scans with time for one connect per device:
/// - a device back after an outage is found within two scans;
/// - a device that now answers on another of the probe ports is found within seven scans
///   that ask it, or nine if the remembered port is not one of the probe ports.
/// The remembered port is given at least twice the time its last answer took, 1 s at most.
///
/// In memory only: empty after launch.
final class AnsweringPortMemory: Sendable {
    struct Answer: Equatable {
        let port: UInt16
        /// How long the connect that answered took, as a hint for the next one's timeout.
        let connectMs: Double
    }

    /// One listed address's ports for one scan, in the order to ask them.
    struct Plan: Sendable {
        let ip: String
        let ports: [UInt16]
        /// The port the address last answered on, if one is remembered.
        let known: Answer?
        fileprivate let key: String
        /// The entry's state when the plan was made; see ``recordUnanswered(_:connectsMade:)``.
        fileprivate let revision: Int
        /// `ports` without the remembered one: the rotation, from this address's place in it.
        fileprivate let rotation: [UInt16]
        fileprivate let probePorts: [UInt16]
    }

    private struct Entry {
        var answer: Answer?
        /// Where in the probe ports the rotation is; nil if the address was never asked.
        var nextPort: Int?
        /// Scans in a row that asked the address and got no answer.
        var unanswered = 0
        /// Goes up with every change, so a scan can tell its plan is out of date.
        var revision = 0
    }

    /// The memory the apps' scans share.
    static let shared = AnsweringPortMemory()

    /// More addresses than the largest subnet the scanner accepts (/17) never arrive in
    /// one scan; past this the memory starts again instead of growing without limit.
    static let capacity = 32768

    /// One or two lost answers are most likely an outage, so the remembered port stays
    /// first for this many unanswered scans before the rotation gets a turn.
    static let unansweredBeforeRotating = 2

    private let entries = OSAllocatedUnfairLock(initialState: [String: Entry]())

    /// - Parameter listIndex: where the address is in this scan's list. An address never
    ///   asked before starts there in the rotation, so one scan's first tries are spread
    ///   over the ports. After that its place is its own.
    func plan(for ip: String, network: String? = nil, listIndex: Int = 0, probePorts: [UInt16]) -> Plan {
        let key = Self.key(ip, network)
        let entry = entries.withLock { $0[key] } ?? Entry()
        let start = entry.nextPort ?? listIndex
        let rotation = probePorts.indices.map { probePorts[(start + $0) % probePorts.count] }.filter { $0 != entry.answer?.port }
        var ports = rotation
        if let known = entry.answer {
            let rotationFirst = entry.unanswered >= Self.unansweredBeforeRotating && entry.unanswered.isMultiple(of: 2)
            ports = rotationFirst ? [rotation[0], known.port] + rotation.dropFirst() : [known.port] + rotation
        }
        return Plan(ip: ip, ports: ports, known: entry.answer, key: key, revision: entry.revision, rotation: rotation, probePorts: probePorts)
    }

    func remember(_ port: UInt16, connectMs: Double, for ip: String, network: String? = nil) {
        update(Self.key(ip, network)) { entry in
            entry.answer = Answer(port: port, connectMs: connectMs)
            entry.unanswered = 0
        }
    }

    /// The scan made `connectsMade` connects to the address, down `plan.ports` in order,
    /// and none was answered. Does nothing if the entry changed after the plan was made:
    /// another scan has learned something newer about the address.
    func recordUnanswered(_ plan: Plan, connectsMade: Int) {
        guard connectsMade > 0 else { return }
        let rotationTried = plan.ports.prefix(connectsMade).filter { $0 != plan.known?.port }.count
        let next = plan.rotation[rotationTried % plan.rotation.count]
        update(plan.key, ifRevision: plan.revision) { entry in
            entry.nextPort = plan.probePorts.firstIndex(of: next)
            if entry.answer != nil {
                entry.unanswered += 1
            }
        }
    }

    func answer(for ip: String, network: String? = nil) -> Answer? {
        entries.withLock { $0[Self.key(ip, network)]?.answer }
    }

    private static func key(_ ip: String, _ network: String?) -> String {
        "\(network ?? "")|\(ip)"
    }

    private func update(_ key: String, ifRevision revision: Int? = nil, _ change: @Sendable (inout Entry) -> Void) {
        entries.withLock { entries in
            if let revision, (entries[key]?.revision ?? 0) != revision { return }
            if entries.count >= Self.capacity, entries[key] == nil {
                entries.removeAll()
            }
            var entry = entries[key] ?? Entry()
            change(&entry)
            entry.revision += 1
            entries[key] = entry
        }
    }
}
