import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// The insight service the apps use: the on-device model on iOS 27 / macOS 27 and later,
/// and a service that is never available everywhere else (#448).
public enum InsightService {
    public static let shared: any InsightServiceProtocol = make()

    static func make() -> any InsightServiceProtocol {
        #if canImport(FoundationModels)
        if #available(iOS 27.0, macOS 27.0, *) {
            return SystemInsightService()
        }
        #endif
        return UnavailableInsightService()
    }
}

/// Used where the on-device model does not exist. Callers hide their affordance.
public struct UnavailableInsightService: InsightServiceProtocol {
    public init() {}
    public var isAvailable: Bool { false }
    public func explain(_ request: InsightRequest) -> AsyncStream<InsightUpdate> {
        AsyncStream { continuation in
            continuation.yield(.failed)
            continuation.finish()
        }
    }

    public func suggestIdentity(_ evidence: DeviceEvidence) async -> DeviceSuggestion? {
        nil
    }
}

/// Suggests the same identity for every device, for UI tests that need a suggestion on
/// screen without the on-device model (#449). Explanations always fail.
public struct FixedSuggestionInsightService: InsightServiceProtocol {
    /// The suggestion the apps' UI tests expect: a printer from a maker no fixture uses.
    public static let uiTestSuggestion = DeviceSuggestion(
        deviceType: .printer, maker: "Brother", model: "HL-L2350DW", confidence: .high
    )

    private let suggestion: DeviceSuggestion

    public init(suggestion: DeviceSuggestion = Self.uiTestSuggestion) {
        self.suggestion = suggestion
    }

    public var isAvailable: Bool { true }

    public func explain(_ request: InsightRequest) -> AsyncStream<InsightUpdate> {
        AsyncStream { continuation in
            continuation.yield(.failed)
            continuation.finish()
        }
    }

    public func suggestIdentity(_ evidence: DeviceEvidence) async -> DeviceSuggestion? {
        suggestion
    }
}

/// Answers every request at once with a fixed text, for UI tests that need a model-written
/// summary on screen without the on-device model (#491 S6). The answer still goes through
/// `InsightSummarizer`'s checks, so it must state nothing the request doesn't.
public struct FixedAnswerInsightService: InsightServiceProtocol {
    private let answer: String

    public init(answer: String) {
        self.answer = answer
    }

    public var isAvailable: Bool { true }

    public func explain(_ request: InsightRequest) -> AsyncStream<InsightUpdate> {
        AsyncStream { continuation in
            continuation.yield(.finished(answer))
            continuation.finish()
        }
    }

    public func suggestIdentity(_ evidence: DeviceEvidence) async -> DeviceSuggestion? {
        nil
    }
}

#if canImport(FoundationModels)
/// Explains requests with the system language model. Everything stays on the device.
/// Prompts carry addresses and hostnames, so nothing here is logged.
@available(iOS 27.0, macOS 27.0, *)
struct SystemInsightService: InsightServiceProtocol {
    var isAvailable: Bool { SystemLanguageModel.default.isAvailable }

    func explain(_ request: InsightRequest) -> AsyncStream<InsightUpdate> {
        AsyncStream { continuation in
            // Counted from here, before the task runs: interactive for this Mac's own request
            // (companion requests are busy meanwhile), or holding the companion ticket when it
            // answers a phone, so the slot can't be freed before the model starts (#586).
            let task = ModelAdmission.shared.task(.interactive) {
                await Self.stream(request, into: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func stream(_ request: InsightRequest, into continuation: AsyncStream<InsightUpdate>.Continuation) async {
                do {
                    let session = LanguageModelSession(instructions: request.kind.instructions)
                    var text = ""
                    var outputTokens: Int?
                    // Greedy sampling: the same result gets the same explanation, and the model
                    // stays closest to the facts it was given.
                    let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: request.kind.responseTokenLimit)
                    for try await snapshot in session.streamResponse(to: request.prompt, options: options) {
                        text = snapshot.content
                        outputTokens = Self.outputTokens(of: snapshot)
                        continuation.yield(.partial(text))
                    }
                    // The model stops at the token cap without an error: a cut answer isn't finished (#723).
                    continuation.yield(InsightSummarizer.ending(of: text, for: request.kind, outputTokens: outputTokens))
                } catch {
                    continuation.yield(.failed)
                }
    }

    /// How many tokens the model has written, where the SDK reports it. `Snapshot.usage` came
    /// with the iOS 27 SDK (Swift 6.4): built with an older Xcode, as CI's coverage job is, this
    /// is nil and a cut answer is judged by its text alone.
    private static func outputTokens(of snapshot: LanguageModelSession.ResponseStream<String>.Snapshot) -> Int? {
        #if compiler(>=6.4)
        snapshot.usage.output.totalTokenCount
        #else
        nil
        #endif
    }

    func suggestIdentity(_ evidence: DeviceEvidence) async -> DeviceSuggestion? {
        await Self.identity(for: evidence.projection, submission: .local)?.suggestion(from: .device)
    }

    /// The model's unchecked identity answer for `projection`; nil when the model failed or
    /// `submission` refused to start it. The local suggestion and the Mac's answer to a phone's
    /// `identity.v1` both come from here, from the same prompt (#586).
    static func identity(for projection: DeviceEvidenceProjection, submission: ModelSubmission) async -> IdentityRaw? {
        try? await submission.run {
            let session = LanguageModelSession(instructions: DeviceEvidence.instructions)
            // Guided generation into a typed answer; greedy so the same evidence gets the same answer.
            let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 120)
            // Background: registered with the admission control, but never holds companion work back;
            // under a phone's ticket it holds that instead (#586).
            return try await ModelAdmission.shared.runLocal(.background) {
                try await session.respond(to: projection.prompt, generating: GeneratedIdentity.self, options: options).content.raw
            }
        }
    }
}

/// The typed answer the model fills in for ``SystemInsightService/suggestIdentity(_:)``.
@available(iOS 27.0, macOS 27.0, *)
@Generable
private struct GeneratedIdentity {
    @Guide(description: "The kind of device; unknown when the evidence does not show it", .anyOf(DeviceType.allCases.map(\.rawValue)))
    var deviceType: String
    @Guide(description: "The company whose brand is on the device, or empty when the evidence does not name it")
    var maker: String
    @Guide(description: "The device's product model, or empty when the evidence does not name it")
    var model: String
    @Guide(description: "How well the evidence supports the answer", .anyOf(["low", "medium", "high"]))
    var confidence: String

    var raw: IdentityRaw {
        IdentityRaw(deviceType: deviceType, maker: maker, model: model, confidence: confidence)
    }
}
#endif
