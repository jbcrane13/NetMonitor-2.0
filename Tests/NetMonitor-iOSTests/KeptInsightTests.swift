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

    /// Makes the calls the card makes through a recalculation; it does not drive the card itself.
    @Test @MainActor func writingCarriesOnThroughARecalculation() async {
        let (updates, model) = AsyncStream.makeStream(of: InsightUpdate.self)
        let state = ToolInsightState(service: HeldInsightService(updates: updates))
        let writing = state.explain(kept.request)
        for current in [nil, Self.result(latency: 250)] {
            state.resultChanged(to: KeptInsight.shown(kept, current: current))
        }
        #expect(state.phase(for: kept.request) == .generating(""))
        model.yield(.finished("Done."))
        model.finish()
        await writing.value
        #expect(state.phase(for: kept.request) == .finished("Done."))
    }

    /// #1190: Try Again during a recalculation has only the old request to ask about.
    @Test func askingTheSameRequestAgainKeepsItsScore() {
        let again = KeptInsight.asking(kept.request, score: 50, kept: kept)
        #expect(again?.score == 90)
        #expect(KeptInsight.isOutdated(again, score: 50))
        #expect(KeptInsight.asking(Self.result(latency: 250), score: 50, kept: kept)?.score == 50)
    }

    @Test func withNothingExplainedTheCardFollowsTheCurrentResult() {
        let current = Self.result(latency: 30)
        #expect(KeptInsight.shown(nil, current: current) == current)
        #expect(!KeptInsight.isOutdated(nil, score: 68))
    }
}

/// Holds its answer open until the test sends it.
private struct HeldInsightService: InsightServiceProtocol {
    let updates: AsyncStream<InsightUpdate>
    var isAvailable: Bool { true }
    func explain(_: InsightRequest) -> AsyncStream<InsightUpdate> { updates }
    func suggestIdentity(_: DeviceEvidence) async -> DeviceSuggestion? { nil }
}
