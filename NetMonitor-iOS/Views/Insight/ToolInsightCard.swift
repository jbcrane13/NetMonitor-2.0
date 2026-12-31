import NetMonitorCore
import SwiftUI

/// "Explain this result": a plain-language readout of a tool result from the on-device
/// language model (#448). Shows nothing when there is no result or the model is unavailable,
/// which includes every system before iOS 27.
struct ToolInsightCard: View {
    /// Accessibility prefix, such as "whois".
    let screen: String
    /// The result to explain; nil hides the card.
    let request: InsightRequest?
    /// The score behind `request`. With one, an open explanation stays through a recalculation (#749).
    let score: Int?
    /// True inside another card, which already supplies the glass background.
    let isEmbedded: Bool
    /// This device's model, else a connected Mac once the user agreed (#457).
    let routed: RoutedInsightService
    @State private var state: ToolInsightState
    @State private var isAskingForMac = false
    @State private var kept: KeptInsight?

    init(
        screen: String,
        request: InsightRequest?,
        score: Int? = nil,
        isEmbedded: Bool = false,
        routed: RoutedInsightService = PhoneInsight.routed
    ) {
        self.screen = screen
        self.request = request
        self.score = score
        self.isEmbedded = isEmbedded
        self.routed = routed
        _state = State(initialValue: ToolInsightState(service: routed))
    }

    var body: some View {
        // An explanation that failed to start leaves nothing to keep.
        let open = kept.flatMap { state.phase(for: $0.request) == .idle ? nil : $0 }
        // A request that ended stays on screen even if the model went away meanwhile, such as
        // a Mac that disconnected mid-request (#457), so the reader sees it failed.
        if let shown = KeptInsight.shown(open, current: request),
           routed.availability != .unavailable || state.phase(for: shown) != .idle {
            Group {
                if isEmbedded {
                    stack(for: shown, isOutdated: KeptInsight.isOutdated(open, score: score))
                } else {
                    stack(for: shown, isOutdated: false).glassCard()
                }
            }
            // Without `.contain` the card's identifier replaces its button's and texts' (#457).
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("\(screen)_insight_card")
            .onDisappear { state.reset() }
            .onChange(of: request) { _, current in state.resultChanged(to: open?.request ?? current) }
            .modifier(MacInsightConsentAlert(isPresented: $isAskingForMac, consent: routed.consent) {
                explain(shown)
            })
        }
    }

    private func explain(_ request: InsightRequest) {
        kept = KeptInsight.asking(request, score: score, kept: kept)
        state.explain(request)
    }

    private func stack(for shown: InsightRequest, isOutdated: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            content(for: shown)
            if isOutdated, state.phase(for: shown) != .failed {
                earlierScore
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func content(for request: InsightRequest) -> some View {
        switch state.phase(for: request) {
        case .idle:
            Button {
                // A Mac could write it but the user hasn't said yes: ask first (#457).
                if routed.availability == .needsConsent {
                    isAskingForMac = true
                } else {
                    explain(request)
                }
            } label: {
                Label("Explain this result", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
            }
            .accessibilityIdentifier("\(screen)_insight_button_explain")
        case let .generating(text):
            HStack(spacing: 8) {
                header
                ProgressView().controlSize(.small)
            }
            keyPoints(request)
            if !text.isEmpty {
                explanation(text)
                generatedNote
            }
        case let .finished(text):
            header
            keyPoints(request)
            explanation(text)
            generatedNote
        case .failed:
            header
            Text("This result couldn't be explained.")
                .font(.subheadline)
                .foregroundStyle(Theme.Colors.textSecondary)
            Button("Try Again") { explain(self.request ?? request) }
                .font(.subheadline)
                .accessibilityIdentifier("\(screen)_insight_button_retry")
        }
    }

    @ViewBuilder
    private var earlierScore: some View {
        Text("This describes the earlier score.")
            .font(.subheadline)
            .foregroundStyle(Theme.Colors.warning)
            .accessibilityIdentifier("\(screen)_insight_label_outdated")
        // Nil while the score is recalculated, or with no model to ask.
        if let request = KeptInsight.newScoreRequest(request, availability: routed.availability) {
            Button("Explain the new score") { explain(request) }
                .font(.subheadline)
                .accessibilityIdentifier("\(screen)_insight_button_explainNew")
        }
    }

    /// The judgements the app computed, shown word for word. The model's text below can
    /// leave one out or contradict it, so these are what the reader can rely on.
    @ViewBuilder
    private func keyPoints(_ request: InsightRequest) -> some View {
        if !request.observations.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(request.observations, id: \.self) { point in
                    Label(point, systemImage: "checkmark.circle")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityIdentifier("\(screen)_insight_list_keyPoints")
        }
    }

    private var generatedNote: some View {
        Text(state.source == .mac
            ? "Written by the on-device model on your Mac. Check it against the key points and the result."
            : "Summary generated on this device. Check it against the key points and the result.")
            .font(.caption2)
            .foregroundStyle(Theme.Colors.textSecondary)
            .accessibilityIdentifier("\(screen)_insight_label_generated")
    }

    private var header: some View {
        Label("Explanation", systemImage: "sparkles")
            .font(.headline)
            .foregroundStyle(Theme.Colors.textPrimary)
    }

    private func explanation(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(Theme.Colors.textPrimary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("\(screen)_insight_label_text")
    }
}

/// The explanation a reader has open, kept while its result is recalculated (#749).
struct KeptInsight {
    let request: InsightRequest
    let score: Int

    /// The same request again, such as Try Again during a recalculation, keeps its score (#1190).
    static func asking(_ request: InsightRequest, score: Int?, kept: KeptInsight?) -> KeptInsight? {
        kept?.request == request ? kept : score.map { KeptInsight(request: request, score: $0) }
    }

    static func shown(_ kept: KeptInsight?, current: InsightRequest?) -> InsightRequest? { kept?.request ?? current }
    static func isOutdated(_ kept: KeptInsight?, score: Int?) -> Bool { kept != nil && score != nil && kept?.score != score }
    static func newScoreRequest(_ current: InsightRequest?, availability: InsightAvailability) -> InsightRequest? {
        availability == .unavailable ? nil : current
    }
}
