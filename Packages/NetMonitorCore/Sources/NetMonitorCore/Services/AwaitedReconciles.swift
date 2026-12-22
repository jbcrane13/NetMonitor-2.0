import Foundation

/// Which finished replacement scans still await their own reconcile (#718), by network: nil is the
/// phone's network, an ID a manual network.
///
/// A scan is known by the date it was published under. Only the reconcile of that very scan ends
/// what its network is owed. A later scan's reconcile proves something else: scans are reconciled
/// oldest first, so the earlier one will never be. It was passed over (published over before the
/// saved-device updater took it, or given up after failed saves), and its network is owed again.
public struct AwaitedReconciles: Sendable {
    public enum Standing: Sendable, Equatable {
        /// Its own reconcile has happened.
        case reconciled
        /// Its own reconcile may still come.
        case awaited
        /// A later scan was reconciled without it: it never will be.
        case passedOver
    }

    /// What one reconcile settled.
    public struct Settled: Sendable, Equatable {
        public var reconciled: Set<UUID?> = []
        public var passedOver: Set<UUID?> = []
    }

    /// How many reconciled dates are remembered, for a scan reconciled before its caller reports it.
    public static let datesKept = 8

    private var awaited: [UUID?: Date] = [:]
    /// The dates of the last scans reconciled, oldest first.
    private var reconciledDates: [Date] = []
    private var latest: Date?

    public init() {}

    /// The date of the finished scan `network` awaits the reconcile of.
    public func date(for network: UUID?) -> Date? {
        awaited[network]
    }

    /// A replacement of `network` ran to the end as the scan published at `date`.
    public mutating func finished(_ network: UUID?, at date: Date) -> Standing {
        awaited[network] = nil
        if reconciledDates.contains(date) {
            return .reconciled
        }
        if let latest, date < latest {
            return .passedOver
        }
        awaited[network] = date
        return .awaited
    }

    /// The scan published at `date` was reconciled.
    public mutating func reconciled(at date: Date) -> Settled {
        reconciledDates = Array((reconciledDates + [date]).suffix(Self.datesKept))
        latest = max(date, latest ?? date)
        var settled = Settled()
        for (network, finished) in awaited where finished <= date {
            if finished == date {
                settled.reconciled.insert(network)
            } else {
                settled.passedOver.insert(network)
            }
            awaited[network] = nil
        }
        return settled
    }

    /// `network` awaits nothing: its finished scan was dropped, or it is owed nothing more.
    public mutating func forget(_ network: UUID?) {
        awaited[network] = nil
    }
}
