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

    @Test("an answer that used its whole token allowance was cut, however it happens to end")
    func anAnswerThatReachedTheCapIsNotFinished() {
        // Cut inside an address: the text ends with a full stop, but the model was stopped.
        #expect(InsightSummarizer.ending(of: "The next hop is 192.", for: .explanation, outputTokens: 220) == .failed)
        // Cut right after a sentence: nothing in the text shows it, only the count does.
        #expect(InsightSummarizer.ending(of: "The trace reached the destination.", for: .explanation, outputTokens: 220) == .failed)
        // The model's count can pass the cap by a few tokens (measured: 16 for a cap of 8).
        #expect(InsightSummarizer.ending(of: "The trace reached the destination.", for: .explanation, outputTokens: 226) == .failed)
        #expect(InsightSummarizer.ending(of: "Garage Camera dropped off your network.", for: .notification, outputTokens: 80) == .failed)
    }

    @Test("a notification cut on a later line keeps its whole first line")
    func aNotificationCutAfterItsFirstLineIsFinished() {
        // Only the first line is used, so a cap reached while reciting facts below it cost nothing.
        let answer = "Garage Camera dropped off your network.\nFacts: Garage Camera, last seen 10:42, signal"
        #expect(InsightSummarizer.ending(of: answer, for: .notification, outputTokens: 80) == .finished(answer))
        #expect(InsightSummarizer.ending(of: answer, for: .notification, outputTokens: 83) == .finished(answer))
        // The cut is in the first line itself: one line, or a first line that doesn't end a sentence.
        #expect(InsightSummarizer.ending(of: "Garage Camera dropped off your network.\n", for: .notification, outputTokens: 80) == .failed)
        #expect(InsightSummarizer.ending(of: "Garage Camera dropped off\nyour network.", for: .notification, outputTokens: 80) == .failed)
        // Every line of an explanation is used, so the cap still decides.
        #expect(InsightSummarizer.ending(of: "The trace reached it.\nThe slowest hop was 192.", for: .explanation, outputTokens: 220) == .failed)
    }

    @Test("an answer that stopped short of its allowance and ends a sentence is finished")
    func anAnswerUnderTheCapIsFinished() {
        // Measured on the system model: whole explanations take about 105 of the 220 tokens.
        let answer = "The trace reached the destination in 6 hops. Nothing on the way was slow."
        #expect(InsightSummarizer.ending(of: answer, for: .explanation, outputTokens: 105) == .finished(answer))
        #expect(InsightSummarizer.ending(of: answer, for: .explanation, outputTokens: 219) == .finished(answer))
        // Under the cap but stopped mid-sentence, as an interruption would leave it.
        #expect(InsightSummarizer.ending(of: "The trace reached the", for: .explanation, outputTokens: 5) == .failed)
    }

    @Test("a whole sentence may close a quote, a bracket or emphasis after its full stop")
    func closingMarksAfterTheFullStopAreComplete() {
        for answer in [
            "The router reported \"Destination unreachable.\"",
            "The router reported \u{201C}Destination unreachable.\u{201D}",
            "The last hop answered (the destination is up.)",
            "The path is working. **Nothing here needs attention.**",
            "The path is working. _Nothing here needs attention._",
            "The router said 'no route to host.'",
            "The trace stopped at hop 4, and the hops after it did not answer\u{2026}"
        ] {
            #expect(InsightSummarizer.ending(of: answer, for: .explanation) == .finished(answer), "\(answer)")
        }
    }

    @Test("closing marks alone, or after an unfinished sentence, are not an ending")
    func closingMarksWithoutAFullStopAreNotComplete() {
        #expect(InsightSummarizer.ending(of: "The router reported \"Destination", for: .explanation) == .failed)
        #expect(InsightSummarizer.ending(of: "The path is **working**", for: .explanation) == .failed)
        #expect(InsightSummarizer.ending(of: "\")", for: .explanation) == .failed)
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
