import Testing
@testable import NetMonitorCore

/// How this device's model stream ends (#723): the model stops quietly at its token cap, so
/// the last update has to say whether the text is a whole answer.
@Suite("Insight stream ending")
struct InsightStreamEndingTests {
    @Test("an answer that ends its last sentence is finished, word for word")
    func aWholeAnswerIsFinished() {
        let answer = "The trace reached the destination in 6 hops. Nothing on the way was slow."
        #expect(InsightSummarizer.ending(of: answer, for: .explanation) == .finished(answer))
        #expect(InsightSummarizer.ending(of: "Is the router on?", for: .explanation) == .finished("Is the router on?"))
        #expect(InsightSummarizer.ending(of: "Your download is fast!\n", for: .explanation) == .finished("Your download is fast!\n"))
    }

    @Test("an answer the token cap cut mid-sentence is reported as failed, not as finished")
    func aCutAnswerIsNotFinished() {
        // What the system model returned under a 12-token cap (#723 research): no error, just a stop.
        #expect(InsightSummarizer.ending(of: "The trace reached the destination at 57.0 ms", for: .explanation) == .failed)
        #expect(InsightSummarizer.ending(of: "The trace reached the destination. The slowest hop was", for: .explanation) == .failed)
    }

    @Test("no text at all is a failure")
    func anEmptyAnswerFails() {
        #expect(InsightSummarizer.ending(of: "", for: .explanation) == .failed)
        #expect(InsightSummarizer.ending(of: " \n", for: .explanation) == .failed)
    }

    @Test("a notification is judged by the one line that is used, as the summarizer does")
    func aNotificationIsJudgedByItsFirstLine() {
        let answer = "Garage Camera dropped off your network.\nFacts: Garage Camera, offline"
        #expect(InsightSummarizer.ending(of: answer, for: .notification) == .finished(answer))
        #expect(InsightSummarizer.ending(of: "Garage Camera dropped off your", for: .notification) == .failed)
    }
}
