import Foundation
import Testing
@testable import NetMonitorCore

/// #718, review round 8: a finished replacement is settled by its own scan's reconcile, never by
/// the date order of another scan's.
@Suite("Awaited reconciles")
struct AwaitedReconcilesTests {
    private let office: UUID? = UUID()
    private let lab: UUID? = UUID()

    private func at(_ second: Double) -> Date {
        Date(timeIntervalSince1970: second)
    }

    @Test func itsOwnReconcileSettlesAFinishedReplacement() {
        var awaited = AwaitedReconciles()
        let standing = awaited.finished(office, at: at(10))
        let settled = awaited.reconciled(at: at(10))

        #expect(standing == .awaited)
        #expect(settled.reconciled == [office])
        #expect(settled.passedOver.isEmpty)
        #expect(awaited.date(for: office) == nil)
    }

    @Test func anEarlierScansReconcileSettlesNothing() {
        var awaited = AwaitedReconciles()
        _ = awaited.finished(office, at: at(10))
        let settled = awaited.reconciled(at: at(5))

        #expect(settled == AwaitedReconciles.Settled())
        #expect(awaited.date(for: office) == at(10))
    }

    /// A finished at 10 and was never saved (missed, or given up after failed saves); an unrelated
    /// scan B is saved at 20. A is not reconciled: it is reported as passed over, not as done.
    @Test func aLaterScansReconcileMarksItPassedOverNotReconciled() {
        var awaited = AwaitedReconciles()
        _ = awaited.finished(office, at: at(10))
        _ = awaited.finished(nil, at: at(20))
        let settled = awaited.reconciled(at: at(20))

        #expect(settled.reconciled == [nil])
        #expect(settled.passedOver == [office])
        #expect(awaited.date(for: office) == nil, "it awaits nothing more: its network is owed again by the caller")
    }

    @Test func aReconcileBeforeTheReplacementReportsStillSettlesIt() {
        var awaited = AwaitedReconciles()
        _ = awaited.reconciled(at: at(10))
        _ = awaited.reconciled(at: at(30))
        let standing = awaited.finished(office, at: at(10))

        #expect(standing == .reconciled, "by its own date, though a later scan was reconciled since")
        #expect(awaited.date(for: office) == nil)
    }

    @Test func aReplacementReportedAfterALaterScansReconcileWasPassedOver() {
        var awaited = AwaitedReconciles()
        _ = awaited.reconciled(at: at(30))
        let standing = awaited.finished(office, at: at(10))

        #expect(standing == .passedOver)
        #expect(awaited.date(for: office) == nil)
    }

    @Test func anEmptyScansReconcileSettlesOnlyItsOwnReplacement() {
        var awaited = AwaitedReconciles()
        _ = awaited.finished(office, at: at(10))
        _ = awaited.finished(lab, at: at(12))
        // The office scan found nothing; its reconcile names no network, only its date.
        let settled = awaited.reconciled(at: at(10))

        #expect(settled.reconciled == [office])
        #expect(settled.passedOver.isEmpty)
        #expect(awaited.date(for: lab) == at(12))
    }

    @Test func aForgottenReplacementIsSettledByNothing() {
        var awaited = AwaitedReconciles()
        _ = awaited.finished(office, at: at(10))
        awaited.forget(office)
        let settled = awaited.reconciled(at: at(10))

        #expect(settled == AwaitedReconciles.Settled())
    }

    @Test func aNewerReplacementOfTheSameNetworkTakesTheOlderOnesPlace() {
        var awaited = AwaitedReconciles()
        _ = awaited.finished(office, at: at(10))
        _ = awaited.finished(office, at: at(15))
        let early = awaited.reconciled(at: at(10))
        let own = awaited.reconciled(at: at(15))

        #expect(early == AwaitedReconciles.Settled())
        #expect(own.reconciled == [office])
    }

    @Test func onlyTheLastFewReconciledDatesAreRemembered() {
        var awaited = AwaitedReconciles()
        for second in 1...(AwaitedReconciles.datesKept + 1) {
            _ = awaited.reconciled(at: at(Double(second)))
        }
        let forgotten = awaited.finished(office, at: at(1))
        let remembered = awaited.finished(lab, at: at(2))

        #expect(forgotten == .passedOver, "an older reconcile than those kept reads as passed over: one more scan, never a lost one")
        #expect(remembered == .reconciled)
    }
}
