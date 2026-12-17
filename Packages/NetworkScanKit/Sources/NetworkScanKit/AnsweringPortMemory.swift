import os

/// What the TCP probe keeps about each listed address between scans (#728): the port it
/// last answered a connect on, and which port to ask it on next.
///
/// The probe asks a listed device on one port at a time, and a scan with many silent
/// devices has time for one port each. So each address has its own place in the port
/// rotation, moved on only by connects actually made to it, and a device that answered
/// is asked on that port first, with the time that answer took.
///
/// In memory only: empty after launch. It is keyed by address and knows nothing of
/// networks, so on another network with the same addresses, or after an address has gone
/// to another device, an entry can be wrong. A wrong remembered port takes the device's
/// first connect, with up to 1 s of timeout, and in a scan with time for one connect each
/// that is the device's only connect. It is replaced when another port answers. It is
/// dropped after two scans in a row in which other devices answered and this one didn't.
/// When nothing answers at all (most likely the network is gone) it stays first for two
/// scans, then takes turns with the rotation, so a device that moved to another port is
/// reached within nine scans that ask it.
final class AnsweringPortMemory: Sendable {
    struct Answer: Equatable {
        let port: UInt16
        /// How long the connect that answered took, as a hint for the next one's timeout.
        let connectMs: Double
    }

    /// What to ask an address on this scan.
    struct Schedule: Equatable {
        var answer: Answer?
        /// Ask on the rotation's port before the remembered one this scan.
        var rotationFirst = false
        /// Where in the probe ports the rotation is for this address; nil if never asked.
        var nextPort: Int?
    }

    private struct Entry {
        var answer: Answer?
        var nextPort: Int?
        /// Scans in a row in which other listed devices answered and this one didn't.
        var missesAmongAnswers = 0
        /// Scans in a row in which no listed device answered and this one didn't.
        var quietMisses = 0
    }

    /// The memory the apps' scans share.
    static let shared = AnsweringPortMemory()

    /// More addresses than the largest subnet the scanner accepts (/17) never arrive in
    /// one scan; past this the memory starts again instead of growing without limit.
    static let capacity = 32768

    /// One lost answer is not a reason to stop asking a device on its port first.
    static let missesBeforeForgetting = 2

    /// A scan in which nothing answered is most likely the network gone, so the first of
    /// these leave the remembered port first. After them every other scan asks on the
    /// rotation's port first, so a device that moved to another port is still reached.
    static let quietMissesBeforeRotating = 2

    private let entries = OSAllocatedUnfairLock(initialState: [String: Entry]())

    func schedule(for ip: String) -> Schedule {
        entries.withLock { entries in
            guard let entry = entries[ip] else { return Schedule() }
            let quiet = entry.quietMisses
            let rotationFirst = entry.answer != nil && quiet >= Self.quietMissesBeforeRotating && quiet.isMultiple(of: 2)
            return Schedule(answer: entry.answer, rotationFirst: rotationFirst, nextPort: entry.nextPort)
        }
    }

    func remember(_ port: UInt16, connectMs: Double, for ip: String) {
        update(ip) { entry in
            entry.answer = Answer(port: port, connectMs: connectMs)
            entry.missesAmongAnswers = 0
            entry.quietMisses = 0
        }
    }

    /// The address was asked this scan and didn't answer. `nextPort` is the rotation's
    /// next port for it, after the connects made.
    func recordUnanswered(_ ip: String, nextPort: Int, anotherDeviceAnswered: Bool) {
        update(ip) { entry in
            entry.nextPort = nextPort
            guard entry.answer != nil else { return }
            if anotherDeviceAnswered {
                entry.missesAmongAnswers += 1
            } else {
                entry.quietMisses += 1
            }
            if entry.missesAmongAnswers >= Self.missesBeforeForgetting {
                entry.answer = nil
                entry.missesAmongAnswers = 0
                entry.quietMisses = 0
            }
        }
    }

    private func update(_ ip: String, _ change: @Sendable (inout Entry) -> Void) {
        entries.withLock { entries in
            if entries.count >= Self.capacity, entries[ip] == nil {
                entries.removeAll()
            }
            change(&entries[ip, default: Entry()])
        }
    }
}
