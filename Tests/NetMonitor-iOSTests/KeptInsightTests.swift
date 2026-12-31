import Testing
@testable import NetMonitor_iOS
import NetMonitorCore

/// An open explanation of the health score through a recalculation (#749).
struct KeptInsightTests {
    private static func result(latency: Int) -> InsightRequest {
        InsightRequest(subject: "Network health score", facts: ["Latency: \(latency) ms"])
    }

    private let kept = KeptInsight(request: result(latency: 20), score: 90)

    @Test func staysWhileTheScoreIsRecalculated() {
        #expect(KeptInsight.shown(kept, current: nil) == kept.request)
    }

    @Test func newFiguresWithTheSameScoreAreNotOutdated() {
        #expect(KeptInsight.shown(kept, current: Self.result(latency: 21)) == kept.request)
        #expect(!KeptInsight.isOutdated(kept, score: 90))
    }

    @Test func aChangedScoreIsOutdated() {
        #expect(KeptInsight.shown(kept, current: Self.result(latency: 250)) == kept.request)
        #expect(KeptInsight.isOutdated(kept, score: 68))
    }

    /// The Mac that wrote it may be gone: asking again would only clear the card.
    @Test func theNewScoreIsOfferedOnlyWithAModelToAsk() {
        let current = Self.result(latency: 250)
        #expect(KeptInsight.newScoreRequest(current, availability: .unavailable) == nil)
        #expect(KeptInsight.newScoreRequest(current, availability: .needsConsent) == current)
    }

    @Test func withNothingExplainedTheCardFollowsTheCurrentResult() {
        let current = Self.result(latency: 30)
        #expect(KeptInsight.shown(nil, current: current) == current)
        #expect(!KeptInsight.isOutdated(nil, score: 68))
    }
}
