import os

/// The port each address last answered a TCP connect on, kept between scans (#728).
///
/// The TCP probe asks a listed device on one port at a time. A device that answers on one
/// port only is found at once when that port is tried first, so the phase starts each
/// device on the port this remembers, and gives it the time that answer took. In memory
/// only: empty after launch. A wrong entry (the address went to another device) costs one
/// connect a scan until another port answers or it has missed twice in a row.
final class AnsweringPortMemory: Sendable {
    struct Answer: Equatable {
        let port: UInt16
        /// How long the connect that answered took, as a hint for the next one's timeout.
        let connectMs: Double
        fileprivate var misses = 0
    }

    /// The memory the apps' scans share.
    static let shared = AnsweringPortMemory()

    /// More addresses than the largest subnet the scanner accepts (/17) never arrive in
    /// one scan; past this the memory starts again instead of growing without limit.
    static let capacity = 32768

    /// One lost answer is not a reason to stop asking a device on its port first.
    static let missesBeforeForgetting = 2

    private let answers = OSAllocatedUnfairLock(initialState: [String: Answer]())

    func answer(for ip: String) -> Answer? {
        answers.withLock { $0[ip] }
    }

    func remember(_ port: UInt16, connectMs: Double, for ip: String) {
        answers.withLock { answers in
            if answers.count >= Self.capacity, answers[ip] == nil {
                answers.removeAll()
            }
            answers[ip] = Answer(port: port, connectMs: connectMs)
        }
    }

    /// The remembered port had its turn and didn't answer.
    func recordMiss(for ip: String) {
        answers.withLock { answers in
            guard var answer = answers[ip] else { return }
            answer.misses += 1
            answers[ip] = answer.misses >= Self.missesBeforeForgetting ? nil : answer
        }
    }
}
