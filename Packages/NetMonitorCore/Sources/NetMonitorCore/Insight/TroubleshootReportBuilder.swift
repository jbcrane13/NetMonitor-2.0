import Foundation

/// What the model explains for a troubleshooting run, and the check its answer must pass (#451).
public struct TroubleshootReport: Sendable, Equatable {
    public let request: InsightRequest
    /// The top-ranked finding, whose subject the answer must name.
    public let top: TroubleshootFinding

    /// Whether `answer` names the top finding's subject, on top of `InsightSummarizer`'s checks.
    /// Lessons from #454/#455: an answer can pass number grounding while explaining the wrong cause.
    /// It must also not deny it: see `TroubleshootReportBuilder.denies(_:top:)`. A false drop only
    /// hides the text; the findings stay on screen.
    public func accepts(_ answer: String) -> Bool {
        let text = answer.lowercased()
        guard TroubleshootReportBuilder.subjectWords(for: top).contains(where: text.contains) else { return false }
        return !TroubleshootReportBuilder.denies(text, top: top)
    }
}

/// Builds the `.summary` request for a finished run (#451). Pure. The facts are the top finding with
/// its own values and the other findings by title; the step results stay on screen and out of the
/// prompt, so the model can't pair a value with the wrong check.
public enum TroubleshootReportBuilder {
    /// The report for `findings` (ranked, as `TroubleshootRules` returns them), or nil when there
    /// is nothing to explain, or when a modem light is among them: no model wording then (#629
    /// review), since a check on its text can't stop it contradicting the lights. See `appSummary`.
    public static func report(for kind: SymptomKind, findings: [TroubleshootFinding]) -> TroubleshootReport? {
        guard let top = findings.first, !findings.contains(where: \.kind.isModem) else { return nil }
        let subject = "Troubleshooting check: \(kind.title)"
        if top.kind == .noProblem {
            return TroubleshootReport(
                request: InsightRequest(
                    subject: subject,
                    facts: ["Result: \(top.title). \(top.detail)"],
                    observations: ["No problem was found on this network.", "Next step: \(top.nextStep)"],
                    kind: .summary
                ),
                top: top
            )
        }
        // Only the top cause carries figures; the others are named, so no figure can be paired with
        // the wrong cause (#451 review).
        var facts = ["Most likely cause (\(top.title)): \(top.detail)"] + findings.dropFirst().map { "Also found: \($0.title)" }
        // A name inside a longer fact is refused by `InsightTextFilter`; stated whole, it may be repeated.
        var names: [String] = []
        for finding in findings where [.dnsFailed, .dnsSlow, .siteNotAnswering].contains(finding.kind) {
            if let name = finding.subject, !names.contains(name) {
                names.append(name)
            }
        }
        facts += names.map { "Name checked: \($0)" }
        return TroubleshootReport(
            request: InsightRequest(
                subject: subject,
                facts: facts,
                observations: ["Most likely cause: \(top.title).", "Next step: \(top.nextStep)"],
                kind: .summary
            ),
            top: top
        )
    }

    /// The app's own summary of a run with a modem finding (#629 review): the most likely cause,
    /// then each modem finding, each with its fixed next step. Nil without a modem finding.
    public static func appSummary(for findings: [TroubleshootFinding]) -> String? {
        guard findings.contains(where: \.kind.isModem) else { return nil }
        // A light worth a look is never the lead (#629 review).
        let lead = findings.first { $0.kind != .modemCheck }
        var lines: [String] = []
        if let lead {
            lines.append(lead.kind == .noProblem ? "No problem found in the checks." : "Most likely cause: \(lead.title). Next step: \(lead.nextStep)")
        }
        for finding in findings where finding.kind.isModem && finding.id != lead?.id {
            let label = lines.isEmpty ? "" : finding.kind == .modemCheck ? "Also worth a look: " : "Also: "
            lines.append("\(label)\(finding.title). Next step: \(finding.nextStep)")
        }
        return lines.joined(separator: " ")
    }

    // MARK: - Denials (#451 review)

    /// Words that say a finding's subject is fine, checked only near the subject. "Working" counts only for
    /// a device or site ("example.com is working"); "check it is powered on and working" is advice,
    /// which is skipped. A failed lookup has no healthy words beyond "fine/fast/…": "DNS is not
    /// resolving" describes the failure itself.
    static func healthyWords(for kind: TroubleshootFinding.Kind) -> Set<String> {
        switch kind {
        case .weakSignal: ["fine", "good", "strong", "excellent", "healthy", "solid"]
        case .gatewayLoss: ["negligible", "minimal", "0%", "zero", "none", "no"]
        case .unstableRouterLink: ["stable", "steady", "smooth", "negligible", "minimal", "fine"]
        case .dnsFailed, .dnsSlow: ["fine", "fast", "quick", "normal", "healthy"]
        case .deviceOffline, .siteNotAnswering: ["connected", "online", "awake", "reachable", "responding", "answering", "up", "working"]
        case .ispSlow: ["fine", "normal", "fast", "usual"]
        // Never sent to the model (`report(for:findings:)`).
        case .modemProblem, .modemCheck, .noProblem: []
        }
    }

    /// What a finding claims, negated in a denial ("not weak", "isn't offline").
    static let findingStates: Set<String> = [
        "weak", "slow", "slower", "unstable", "offline", "asleep", "down", "fail", "failed", "failing", "broken", "lossy"
    ]
    /// Words that negate the word after them.
    static let negators: Set<String> = ["not", "no", "never", "isn't", "wasn't", "aren't", "doesn't", "didn't", "stopped", "longer"]
    /// An all-clear denied by naming a problem.
    static let problemWords: Set<String> = ["weak", "loss", "slow", "slower", "offline", "unstable", "failed", "failing", "down"]
    /// The app's verdict for a finding whose subject has no verdict of its own (#577, PR #684
    /// review): a part that names the subject without one of these words, not negated, is dropped,
    /// so "your signal is great / okay / not bad" and "nothing weak about your signal" never stand
    /// next to "weak". When unsure, the check rejects and the user sees the app's own text; a
    /// correct sentence that talks about the signal without saying "weak" ("find where the signal
    /// drops") is dropped on purpose.
    static func verdictWords(for kind: TroubleshootFinding.Kind) -> Set<String>? {
        kind == .weakSignal ? ["weak", "weaker"] : nil
    }

    /// Words that negate a verdict said later in the same part, across modifiers: "not at all
    /// weak", "nowhere near weak", "hardly weak", "far from weak", "nothing weak".
    static let verdictNegators = negators.union(["nothing", "nowhere", "hardly", "barely", "scarcely", "far"])

    /// Whether `words` (one part of a sentence) says one of `verdict` with no negation anywhere
    /// before it (PR #684 post-merge review). When unsure, the part doesn't restate the verdict
    /// and the user sees the app's own text: "far from the router, the signal is weak" is dropped too.
    static func restates(_ verdict: Set<String>, in words: [String]) -> Bool {
        words.indices.contains { index in
            verdict.contains(words[index]) && words[..<index].allSatisfy { !verdictNegators.contains($0) }
        }
    }

    /// Comparisons that call a subject worse than the healthy word after "than" (#699). "lower" and
    /// "higher" are left out: whether they are bad news depends on the subject.
    static let worseThan: Set<String> = ["slower", "worse", "longer"]
    /// Before such a comparison these (and any "n't") make it an all-clear: "none were slower than normal".
    static let comparisonNegators = verdictNegators
        .union(["none", "neither", "nor", "without", "cannot", "zero", "0", "few", "rarely", "unlikely", "false", "untrue"])
    /// All that may stand before "is slower than" for it to be a plain comparison.
    static let comparisonLead: Set<String> = ["your", "the", "internet", "dns", "speed", "connection", "lookup", "lookups"]

    /// Words before and after the subject that count as near it.
    static let window = (before: 3, after: 5)

    /// Whether `text` (lowercased) denies `top`. Each sentence is split at "but", and each part
    /// judged alone. Near an occurrence of the subject, a part denies the finding when it has a
    /// healthy word for it that isn't negated ("packet loss was negligible", "the printer is
    /// awake"), negates the finding's state or cause ("not weak", "not the problem"), or calls the
    /// subject no problem ("no signal problem"), or names a subject that has a verdict word without
    /// saying it (`verdictWords`). Advice ("check that …", "make sure …") is skipped. For an
    /// all-clear, a part that names a problem denies it.
    ///
    /// The healthy word of a plain comparison is not one (#699): "your internet is slower than
    /// usual", with only `comparisonLead` before the verb, no question, and nothing after "than",
    /// anywhere in the answer, that negates it or calls something healthy.
    static func denies(_ text: String, top: TroubleshootFinding) -> Bool {
        // The finding's own name stays whole: the dots in "example.com" don't end a sentence.
        let name = top.subject?.lowercased() ?? ""
        let placeholder = "\u{1}"
        // Advice is skipped a part at a time, so beside it a decimal point still splits.
        let decimalPoint = isAdvice(tokens(text)) ? "(?!)" : #"(?<=\d)\.(?=\d)"#
        let parts = (name.isEmpty ? text : text.replacingOccurrences(of: name, with: placeholder))
            // A decimal point ("-80.5 dBm") doesn't end a sentence (#698).
            // Masked with a letter, so "10.0%" never reads as "0%".
            .replacingOccurrences(of: decimalPoint, with: "d", options: .regularExpression)
            .components(separatedBy: CharacterSet(charactersIn: ".;!?\n"))
            .flatMap { $0.components(separatedBy: " but ") }
            .map { tokens($0.replacingOccurrences(of: placeholder, with: name)) }
        if top.kind == .noProblem {
            return text.range(of: #"\b(found|there\s+(is|are|was|were))\s+(a|an|some|several)\s+(problem|issue)"#, options: .regularExpression) != nil
                || parts.contains { !Set($0).isDisjoint(with: problemWords) }
        }
        let subjects = subjectWords(for: top).map(tokens)
        let healthy = healthyWords(for: top.kind)
        // "…, but it worked fine" takes a comparison back (#699).
        let later = tokens(text).drop { $0 != "than" }.dropFirst(2)
        let unqualified = !text.contains("?") && !later.contains { healthy.contains($0) || comparisonNegators.contains($0) || $0.hasSuffix("n't") }
        return parts.contains { part in
            guard !isAdvice(part) else { return false }
            let found = occurrences(of: subjects, in: part)
            if !found.isEmpty, let verdict = verdictWords(for: top.kind), !restates(verdict, in: part) {
                return true
            }
            return found.contains { range in
                let lower = max(0, range.lowerBound - window.before), upper = min(part.count, range.upperBound + window.after)
                let near = Array(part[lower..<upper])
                for (index, word) in near.enumerated() {
                    let previous = index > 0 ? near[index - 1] : nil
                    // "slower than usual" compares; it doesn't call the speed usual.
                    let at = lower + index
                    let compares = unqualified && at > 2 && part[at - 1] == "than" && worseThan.contains(part[at - 2])
                        && ["is", "are", "was", "were"].contains(part[at - 3]) && part[..<(at - 3)].allSatisfy(comparisonLead.contains)
                    if !compares, healthy.contains(word), !(previous.map(negators.contains) ?? false),
                       !negators.contains(word) || top.kind == .gatewayLoss {
                        return true
                    }
                    if negators.contains(word), word != "stopped", index + 1 < near.count {
                        let next = near[index + 1], after = index + 2 < near.count ? near[index + 2] : ""
                        if findingStates.contains(next) || (next == "the" && ["cause", "problem", "issue", "culprit"].contains(after)) {
                            return true
                        }
                    }
                }
                // "no signal problem", "no DNS issue".
                let before = Array(part[lower..<range.lowerBound])
                let following = range.upperBound < part.count ? part[range.upperBound] : ""
                return before.contains("no") && ["problem", "problems", "issue", "issues"].contains(following)
            }
        }
    }

    /// Words of `text`: lowercased, split at anything but letters, digits, "%" and apostrophes.
    static func tokens(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .split { !($0.isLetter || $0.isNumber || $0 == "%" || $0 == "'") }
            .map(String.init)
    }

    /// Where any of `subjects` (each a word sequence) occurs in `words`.
    static func occurrences(of subjects: [[String]], in words: [String]) -> [Range<Int>] {
        subjects.filter { !$0.isEmpty && $0.count <= words.count }.flatMap { subject in
            (0...(words.count - subject.count)).compactMap { start in
                Array(words[start..<start + subject.count]) == subject ? start..<start + subject.count : nil
            }
        }
    }

    /// Advice to the reader, not a claim about the network: "check that it is connected".
    static func isAdvice(_ words: [String]) -> Bool {
        let text = words.joined(separator: " ")
        return ["check that", "check the", "check if", "check it", "make sure", "ensure", "verify"].contains { text.contains($0) }
    }

    /// Lowercased words, any one of which names `finding`'s subject.
    static func subjectWords(for finding: TroubleshootFinding) -> [String] {
        switch finding.kind {
        case .weakSignal: ["signal"]
        case .gatewayLoss: ["packet loss", "lost", "loss"]
        case .unstableRouterLink: ["unstable", "jitter", "latency", "delay", "stutter"]
        case .dnsFailed, .dnsSlow: ["dns"]
        case .deviceOffline, .siteNotAnswering: [finding.subject?.lowercased()].compactMap(\.self)
        case .ispSlow: ["slower", "speed", "slow"]
        case .modemProblem, .modemCheck: ["modem"]
        case .noProblem:
            ["no problem", "no issue", "any problem", "any issue", "nothing wrong", "didn't find", "did not find", "found nothing", "without finding"]
        }
    }
}
