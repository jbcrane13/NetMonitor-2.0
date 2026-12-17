import os

/// What the TCP probe keeps about each listed address between scans (#728): the ports it
/// answered a connect on, and which port to try next.
///
/// A scan with many silent devices has time for one turn per device. A device's turn is
/// the ports it answered on before, most recent first, and then one more port from the
/// rotation; a device that never answered gets the one rotation port. Each address has its
/// own place in the rotation, moved on only by connects actually made to it.
///
/// **Nothing here knows which network a scan is of.** Entries are kept by the scan's
/// ``ScanContext/networkID`` and address, but that ID is not a network's identity: it can be
/// nil, and the apps' profile IDs can be the same for two networks (the iPhone's is made
/// from interface and subnet). So one entry can be fed by scans of several networks, in any
/// order, and the rules have to hold then too:
/// - Every remembered port is asked on every scan that asks the address, before anything
///   else. A device that answers on a remembered port is found, whatever was scanned in
///   between. Up to ``maxAnswers`` ports are remembered.
/// - The rotation port in the same turn is how a port not remembered is found. A scan that
///   finds the device doesn't move the rotation, so another network's scans can't use up
///   this one's place.
/// - An address with nothing remembered has only the rotation, which two networks scanned
///   in turn could keep in step with (each seeing the same ports for ever). So now and then
///   (``extraStepOdds``) the rotation moves one port further. That makes "found within four
///   scans" a likelihood, not a bound.
/// - A remembered port is dropped only after ``missesBeforeDropping`` scans in a row that
///   tried it and got nothing, and never if it is the most recent one.
///
/// The cost: a silent device with ports remembered takes that many connects and one more
/// per scan, where a device never heard from takes one.
///
/// A scan's observations are kept aside and applied together by ``Scan/commit()``, so a
/// scan that is cancelled or no longer of the current network changes nothing. Scans are
/// numbered as they start, and an older scan never changes what a newer one wrote.
///
/// In memory only: empty after launch.
final class AnsweringPortMemory: Sendable {
    struct Answer: Equatable {
        let port: UInt16
        /// How long the connect that answered took, as a hint for the next one's timeout.
        let connectMs: Double
    }

    /// Where the random choices come from, so tests can fix them.
    struct Chance: Sendable {
        enum Draw {
            /// Which listed device a scan starts with.
            case listStart
            /// Whether the rotation moves one port further than the connects made.
            case extraStep
        }

        /// A number from 0 up to, not including, the given count.
        let below: @Sendable (Int, Draw) -> Int

        static let system = Chance { count, _ in Int.random(in: 0..<count) }
        /// Always 0: the list starts at its first device and the rotation never skips.
        static let never = Chance { _, _ in 0 }
    }

    /// One listed address's ports for one scan.
    struct Plan: Sendable {
        let ip: String
        /// The ports to ask, a turn at a time: every device has its first turn before any
        /// has its second.
        let turns: [[UInt16]]
        /// The ports the address answered on before, most recent first.
        let known: [Answer]
        fileprivate let key: String
        /// The entry's state when the plan was made.
        fileprivate let revision: Int
        /// The probe ports not remembered, from this address's place in the rotation.
        fileprivate let rotation: [UInt16]
        fileprivate let probePorts: [UInt16]
        fileprivate let extraStep: Bool
    }

    private struct Entry {
        var answers: [Answer] = []
        /// For each remembered port, the scans in a row that tried it and got no answer.
        var misses: [UInt16: Int] = [:]
        /// Where in the probe ports the rotation is; nil if the address was never asked.
        var nextPort: Int?
        /// Goes up with every change, so a scan can tell its plan is out of date.
        var revision = 0
        /// The number of the newest scan that changed the entry.
        var writtenBy = 0
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var scansStarted = 0
    }

    /// The memory the apps' scans share.
    static let shared = AnsweringPortMemory(chance: .system)

    /// More addresses than the largest subnet the scanner accepts (/17) never arrive in
    /// one scan; past this the memory starts again instead of growing without limit.
    static let capacity = 32768

    /// With the rotation port, a turn is then at most the four connects main made.
    static let maxAnswers = 3
    static let missesBeforeDropping = 4
    /// One time in this many, the rotation moves one port further.
    static let extraStepOdds = 8

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let chance: Chance

    init(chance: Chance = .never) {
        self.chance = chance
    }

    func beginScan(network: String?) -> Scan {
        Scan(memory: self, network: network, number: state.withLock { state in
            state.scansStarted += 1
            return state.scansStarted
        })
    }

    func answers(for ip: String, network: String? = nil) -> [Answer] {
        state.withLock { $0.entries[Self.key(ip, network)]?.answers ?? [] }
    }

    private static func key(_ ip: String, _ network: String?) -> String {
        "\(network ?? "")|\(ip)"
    }

    /// One scan's plans and what it saw. Nothing reaches the memory before ``commit()``.
    final class Scan: Sendable {
        private struct Observation {
            let key: String
            let plan: Plan?
            let connectsMade: Int
            let answer: Answer?
        }

        private let memory: AnsweringPortMemory
        private let network: String?
        private let number: Int
        private let observations = OSAllocatedUnfairLock(initialState: [Observation]())

        fileprivate init(memory: AnsweringPortMemory, network: String?, number: Int) {
            self.memory = memory
            self.network = network
            self.number = number
        }

        /// Which of `count` listed devices to start with. The scan may not have time for
        /// all of them, and always starting with the first would leave the last unasked.
        func listStart(count: Int) -> Int {
            count > 1 ? memory.chance.below(count, .listStart) : 0
        }

        /// - Parameter listIndex: where the address is in this scan's list. An address never
        ///   asked before starts there in the rotation, so one scan's first tries are spread
        ///   over the ports. After that its place is its own.
        func plan(for ip: String, listIndex: Int = 0, probePorts: [UInt16]) -> Plan {
            let key = AnsweringPortMemory.key(ip, network)
            let entry = memory.state.withLock { $0.entries[key] } ?? Entry()
            let remembered = entry.answers.map(\.port)
            let start = entry.nextPort ?? listIndex
            let rotation = probePorts.indices.map { probePorts[(start + $0) % probePorts.count] }.filter { !remembered.contains($0) }
            return Plan(
                ip: ip,
                turns: [remembered + rotation.prefix(1)] + rotation.dropFirst().map { [$0] },
                known: entry.answers,
                key: key,
                revision: entry.revision,
                rotation: rotation,
                probePorts: probePorts,
                extraStep: memory.chance.below(AnsweringPortMemory.extraStepOdds, .extraStep) == AnsweringPortMemory.extraStepOdds - 1
            )
        }

        /// The scan made `connectsMade` connects to the address, down the plan's turns in
        /// order; the last was answered if `answer` is given.
        func record(_ plan: Plan, connectsMade: Int, answer: Answer?) {
            guard connectsMade > 0 else { return }
            observations.withLock { $0.append(Observation(key: plan.key, plan: plan, connectsMade: connectsMade, answer: answer)) }
        }

        /// An address that wasn't listed answered on `answer.port`.
        func remember(_ answer: Answer, for ip: String) {
            let key = AnsweringPortMemory.key(ip, network)
            observations.withLock { $0.append(Observation(key: key, plan: nil, connectsMade: 0, answer: answer)) }
        }

        /// Applies what the scan saw. An observation is left out if a newer scan has
        /// changed the address's entry; so is a miss whose plan is out of date.
        func commit() {
            let seen = observations.withLock { observations in
                defer { observations = [] }
                return observations
            }
            let number = number
            memory.state.withLock { state in
                for observation in seen {
                    var entry = state.entries[observation.key] ?? Entry()
                    guard entry.writtenBy <= number else { continue }
                    let planIsCurrent = observation.plan.map { $0.revision == entry.revision } ?? false
                    guard observation.answer != nil || planIsCurrent else { continue }
                    if state.entries.count >= AnsweringPortMemory.capacity, state.entries[observation.key] == nil {
                        state.entries.removeAll()
                    }
                    AnsweringPortMemory.apply(observation.plan, planIsCurrent, observation.connectsMade, observation.answer, to: &entry)
                    entry.revision += 1
                    entry.writtenBy = number
                    state.entries[observation.key] = entry
                }
            }
        }
    }

    private static func apply(_ plan: Plan?, _ planIsCurrent: Bool, _ connectsMade: Int, _ answer: Answer?, to entry: inout Entry) {
        let tried = planIsCurrent ? Array((plan?.turns.joined() ?? [[UInt16]]().joined()).prefix(connectsMade)) : []
        for port in tried where port != answer?.port && entry.misses[port] != nil {
            entry.misses[port, default: 0] += 1
        }
        if let answer {
            if entry.misses[answer.port] == nil {
                // A port not heard on before: what the others missed until now may have
                // been another network's scans.
                entry.misses = entry.misses.mapValues { _ in 0 }
            }
            entry.answers = Array(([answer] + entry.answers.filter { $0.port != answer.port }).prefix(maxAnswers))
            entry.misses[answer.port] = 0
        } else if let plan, !plan.rotation.isEmpty {
            let rotationTried = tried.filter(plan.rotation.contains).count
            if rotationTried > 0 {
                let next = plan.rotation[(rotationTried + (plan.extraStep ? 1 : 0)) % plan.rotation.count]
                entry.nextPort = plan.probePorts.firstIndex(of: next)
            }
        }
        entry.answers = entry.answers.enumerated()
            .filter { $0.offset == 0 || entry.misses[$0.element.port, default: 0] < missesBeforeDropping }
            .map(\.element)
        entry.misses = entry.misses.filter { port, _ in entry.answers.contains { $0.port == port } }
    }
}
