import Foundation

/// Checks that generated text states no number the app didn't give it (#453). The model
/// miscounts and rounds, so a summary is only used when every number in it, digits or a
/// small number spelled out, appears in the request's subject, facts or key points.
///
/// A request's context (the report's date, an alert's time, a digest's period or day, the
/// past-devices window) is not data (#693). Its numbers ground an answer only where the answer
/// repeats the value whole, so the day of the month never grounds a count.
public enum InsightGrounding {
    /// Whether every number in `text` appears in `request`, compared by value: "1,200" matches
    /// "1200", "45%" matches "45", "three" matches "3". "412" does not match "412.3".
    public static func isGrounded(_ text: String, in request: InsightRequest) -> Bool {
        let context = contextValues(in: request)
        let sources = [request.subject] + request.facts + request.observations
        let given = Set(sources.flatMap { numbers(in: masking(context, in: $0)) })
        return numbers(in: masking(context, in: text)).allSatisfy(given.contains)
    }

    /// The request's context values, as its builder wrote them: "December 3, 2026", "3:03 PM",
    /// "the last 24 hours", "not seen for 7 days". Only summaries and alerts have any.
    static func contextValues(in request: InsightRequest) -> [String] {
        func values(after label: String) -> [String] {
            request.facts.filter { $0.hasPrefix(label) }.map { String($0.dropFirst(label.count)) }
        }
        var found: [String]
        switch request.kind {
        case .notification:
            found = values(after: NotificationSummaryBuilder.timeLabel)
        case .summary:
            found = values(after: ReportSummaryBuilder.dateLabel)
            if request.facts.contains(where: { $0.contains(ReportSummaryBuilder.pastDevicesWindow) }) {
                found.append(ReportSummaryBuilder.pastDevicesWindow)
                // The model also writes "have not been seen for 7 days".
                found.append(ReportSummaryBuilder.pastDevicesWindow.replacingOccurrences(of: "not seen", with: "not been seen"))
            }
            if request.subject == ChangeDigestBuilder.defaultSubject {
                found.append(ChangeDigestBuilder.defaultPeriod)
            } else if let join = request.subject.range(of: ChangeDigestBuilder.daySubjectJoin) {
                // Only a subject that ends in a day as `daySubject` writes it: a question put to
                // Ask Network is a summary's subject too, and its numbers are the asker's.
                let day = String(request.subject[join.upperBound...])
                if day.wholeMatch(of: /[A-Z][a-z]+ \d{1,2}, \d{4}/) != nil {
                    found.append(day)
                }
            }
        case .explanation, .advice:
            found = []
        }
        return found.filter { !$0.isEmpty }
    }

    /// `text` with every whole occurrence of a context value taken out: not one that is part of a
    /// longer number ("13:03 PM" is not "3:03 PM"), in any case and with any spacing.
    static func masking(_ context: [String], in text: String) -> String {
        context.sorted { $0.count > $1.count }.reduce(text) { masked, value in
            let words = value.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
            let pattern = #"(?<!\d)"# + words.joined(separator: #"\s+"#) + #"(?!\d)"#
            guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return masked }
            return expression.stringByReplacingMatches(in: masked, range: NSRange(masked.startIndex..., in: masked), withTemplate: " ")
        }
    }

    /// The numbers in `text`: those written in digits, then those spelled out. Signs are ignored, so "2026-11-22" reads as 2026, 11
    /// and 22, and a dotted address reads the same wherever it is written.
    static func numbers(in text: String) -> [Double] {
        let range = NSRange(text.startIndex..., in: text)
        let digits = digitPattern.matches(in: text, range: range).compactMap { match -> Double? in
            guard let span = Range(match.range, in: text) else { return nil }
            return Double(text[span].replacingOccurrences(of: ",", with: ""))
        }
        let words = wordPattern.matches(in: text, range: range).compactMap { match -> Double? in
            guard let span = Range(match.range(at: 2), in: text) else { return nil }
            // "No one" is not a count.
            if match.range(at: 1).location != NSNotFound {
                return nil
            }
            return spelled[text[span].lowercased()].map(Double.init)
        }
        return digits + words
    }

    /// Small numbers the model may spell out.
    static let spelled: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
        "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12
    ]

    /// A number with optional thousands separators ("1,234,567") or a plain one with an
    /// optional decimal part. "3, 4" is two numbers.
    private static let digitPattern = try! NSRegularExpression( // swiftlint:disable:this force_try
        pattern: #"(?<!\d)(?:\d{1,3}(?:,\d{3})+(?!\d)|\d+)(?:\.\d+)?"#
    )

    private static let wordPattern = try! NSRegularExpression( // swiftlint:disable:this force_try
        pattern: #"\b(no\s+)?(one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)\b"#,
        options: [.caseInsensitive]
    )
}
