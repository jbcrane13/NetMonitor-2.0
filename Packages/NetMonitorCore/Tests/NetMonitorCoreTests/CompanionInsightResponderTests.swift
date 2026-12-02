import Foundation
import Testing
@testable import NetMonitorCore

/// The Mac's side of insight over the companion link (#457), with stand-in models.
struct CompanionInsightResponderTests {
    private static let request = InsightRequest(
        subject: "Port scan of 192.168.1.20",
        facts: ["Open ports (1): 22 (SSH)"],
        observations: ["SSH is open"]
    )

    private static func payload(_ request: InsightRequest = request) -> InsightRequestPayload {
        InsightRequestPayload(requestID: UUID(), request: request)
    }

    @Test("a request gets the model's checked answer, under its own id")
    func answers() async {
        let responder = CompanionInsightResponder(
            service: FixedAnswerInsightService(answer: "SSH is open on this device."),
            admission: ModelAdmission()
        )
        let payload = Self.payload()

        let response = await responder.respond(to: payload, authorization: .always)

        #expect(response.requestID == payload.requestID)
        #expect(response.answer == "SSH is open on this device.")
    }

    @Test("an answer that states a number the request doesn't is refused, as on the device")
    func ungroundedAnswerRefused() async {
        let responder = CompanionInsightResponder(service: FixedAnswerInsightService(answer: "Seven ports are open."), admission: ModelAdmission())
        let response = await responder.respond(to: Self.payload(InsightRequest(subject: "s", facts: ["Open ports (1): 22"])), authorization: .always)
        #expect(response.answer == nil)

        let numeric = CompanionInsightResponder(service: FixedAnswerInsightService(answer: "Port 8080 is open."), admission: ModelAdmission())
        #expect(await numeric.respond(to: Self.payload(), authorization: .always).failureReason == .refused)
    }

    @Test("with the model unavailable the reply says so, and no capability is offered")
    func modelUnavailable() async {
        let responder = CompanionInsightResponder(service: UnavailableInsightService(), admission: ModelAdmission())
        #expect(await responder.respond(to: Self.payload(), authorization: .always).failureReason == .unavailable)
        #expect(responder.capabilities(allowed: true) == nil)
    }

    @Test("a scanning Mac offers no insight capability")
    func noCapabilityWhileScanning() {
        let responder = CompanionInsightResponder(service: FixedAnswerInsightService(answer: "SSH is open."), admission: ModelAdmission())
        #expect(responder.capabilities(allowed: true, isScanning: true) == nil)
        #expect(responder.capabilities(allowed: true, isScanning: false) == ["insight.v1"])
    }

    @Test("with answering turned off the reply is unavailable, and no capability is offered")
    func answeringTurnedOff() async {
        let responder = CompanionInsightResponder(
            service: FixedAnswerInsightService(answer: "SSH is open."),
            admission: ModelAdmission(), isAllowed: { false }
        )
        #expect(await responder.respond(to: Self.payload(), authorization: .always).failureReason == .unavailable)
        #expect(responder.capabilities(allowed: false) == nil)
        #expect(responder.capabilities(allowed: true) == ["insight.v1"])
    }

    @Test("during a Mac scan the model isn't asked and the reply is busy")
    func busyDuringScan() async {
        let model = GatedInsightService()
        let responder = CompanionInsightResponder(service: model, admission: ModelAdmission(), isScanning: { true })
        #expect(await responder.respond(to: Self.payload(), authorization: .always).failureReason == .busy)
        #expect(model.askedCount == 0)
    }

    @Test("a second request while one is being answered is busy; the first still gets its answer")
    func oneAtATime() async {
        let model = GatedInsightService()
        let responder = CompanionInsightResponder(service: model, admission: ModelAdmission())
        let first = Task { await responder.respond(to: Self.payload(), authorization: .always) }
        await waitUntil { model.askedCount == 1 }

        #expect(await responder.respond(to: Self.payload(), authorization: .always).failureReason == .busy)

        model.release(with: "SSH is open.")
        #expect(await first.value.answer == "SSH is open.")
        #expect(model.askedCount == 1)
    }

    @Test("a model that doesn't answer in time gives a timeout")
    func timesOut() async {
        let responder = CompanionInsightResponder(service: GatedInsightService(), admission: ModelAdmission(), timeout: .milliseconds(50))
        #expect(await responder.respond(to: Self.payload(), authorization: .always).failureReason == .timeout)
    }

    @Test("a request over the size cap is refused as too large without asking the model")
    func tooLarge() async {
        let model = GatedInsightService()
        let responder = CompanionInsightResponder(service: model, admission: ModelAdmission())
        let huge = InsightRequest(subject: "s", facts: Array(repeating: String(repeating: "x", count: 1_000), count: 80))
        #expect(await responder.respond(to: Self.payload(huge), authorization: .always).failureReason == .tooLarge)
        #expect(model.askedCount == 0)
    }

    @Test("a request kind this build doesn't know is refused")
    func unknownKind() async throws {
        let json = #"{"requestID":"6B1B5E36-2C0C-4E57-9C1D-3D4A0F5E7A11","kind":"poem","subject":"s","facts":[],"observations":[]}"#
        let payload = try JSONDecoder().decode(InsightRequestPayload.self, from: Data(json.utf8))
        let responder = CompanionInsightResponder(service: FixedAnswerInsightService(answer: "A poem."), admission: ModelAdmission())
        #expect(await responder.respond(to: payload, authorization: .always).failureReason == .refused)
    }

    @Test("a phone revoked while the responder waits on the scan check never reaches the model (#590)")
    func revokedBeforeSubmission() async {
        let service = GatedInsightService()
        let paused = AsyncSignal()
        let resume = AsyncSignal()
        let live = LiveFlag(true)
        let responder = CompanionInsightResponder(service: service, admission: ModelAdmission(), isScanning: {
            await paused.fire()
            await resume.wait()
            return false
        })
        let reply = Task { await responder.respond(to: Self.payload(), authorization: CompanionAuthorization { live.value }) }
        await paused.wait()
        live.value = false
        await resume.fire()
        #expect(await reply.value.failureReason == .unavailable)
        #expect(service.askedCount == 0)
    }

    @Test("the summarizer checks authorization in the step that asks the model: a revoked link is never submitted (#590)")
    func summarizerChecksAtSubmission() async {
        let service = GatedInsightService()
        let revoked = await InsightSummarizer.summary(
            for: Self.request, service: service, timeout: .seconds(1), authorization: CompanionAuthorization { false }
        )
        #expect(revoked == nil)
        #expect(service.askedCount == 0)

        let allowed = Task {
            await InsightSummarizer.summary(for: Self.request, service: service, timeout: .seconds(5), authorization: .always)
        }
        await waitUntil { service.askedCount == 1 }
        service.release(with: "SSH is open on this device.")
        #expect(await allowed.value == "SSH is open on this device.")
    }

    @Test("a cancelled request never reaches the model (#590)")
    func cancelledBeforeSubmission() async {
        let service = GatedInsightService()
        let paused = AsyncSignal()
        let resume = AsyncSignal()
        let responder = CompanionInsightResponder(service: service, admission: ModelAdmission(), isScanning: {
            await paused.fire()
            await resume.wait()
            return false
        })
        let reply = Task { await responder.respond(to: Self.payload(), authorization: .always) }
        await paused.wait()
        reply.cancel()
        await resume.fire()
        #expect(await reply.value.failureReason == .unavailable)
        #expect(service.askedCount == 0)
    }
}

/// Cancelled while it waits on the setting or the scan check, a request spends nothing (#677 review).
struct InsightCancelBeforeAdmissionTests {
    private static func payload() -> InsightRequestPayload {
        InsightRequestPayload(requestID: UUID(), request: InsightRequest(subject: "s", facts: ["a"]))
    }

    @Test("cancelled while waiting on isAllowed or isScanning: no budget spent, no model stream opened", arguments: [true, false])
    func cancelledBeforeAdmission(duringAllowedCheck: Bool) async {
        let service = GatedInsightService()
        let admission = ModelAdmission(companionBudget: 1)
        let paused = AsyncSignal()
        let resume = AsyncSignal()
        let wait: @Sendable () async -> Void = {
            await paused.fire()
            await resume.wait()
        }
        let responder = CompanionInsightResponder(
            service: service, admission: admission,
            isAllowed: {
                if duringAllowedCheck {
                    await wait()
                }
                return true
            },
            isScanning: {
                if !duringAllowedCheck {
                    await wait()
                }
                return false
            }
        )
        let reply = Task { await responder.respond(to: Self.payload(), authorization: .always) }
        await paused.wait()
        reply.cancel()
        await resume.fire()
        #expect(await reply.value.failureReason == .unavailable)
        #expect(service.askedCount == 0, "no model stream was opened")
        let next = admission.admitCompanion()
        #expect(next != nil, "the one request of the budget is still unspent")
        next.map(admission.release)
    }
}

/// A one-shot signal: `wait` returns once `fire` has been called, before or after.
actor AsyncSignal {
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        fired = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }

    func wait() async {
        guard !fired else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// A Bool shared with a `@Sendable` check.
final class LiveFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Answers only when released, and counts the requests it was asked.
final class GatedInsightService: InsightServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [AsyncStream<InsightUpdate>.Continuation] = []
    private var asked = 0

    var isAvailable: Bool { true }

    var askedCount: Int { lock.withLock { asked } }

    func explain(_ request: InsightRequest) -> AsyncStream<InsightUpdate> {
        AsyncStream { continuation in
            lock.withLock {
                asked += 1
                continuations.append(continuation)
            }
        }
    }

    func release(with answer: String) {
        let waiting = lock.withLock {
            defer { continuations.removeAll() }
            return continuations
        }
        for continuation in waiting {
            continuation.yield(.finished(answer))
            continuation.finish()
        }
    }

    func suggestIdentity(_ evidence: DeviceEvidence) async -> DeviceSuggestion? { nil }
}

private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// An insight model like the system one: its work runs in a task of its own, registered with the
/// admission control, and it ignores cancellation until released (#586 review).
final class UncooperativeInsightService: InsightServiceProtocol, Sendable {
    private let admission: ModelAdmission
    private let gate = TestLatch()

    init(admission: ModelAdmission) {
        self.admission = admission
    }

    var isAvailable: Bool { true }
    var isRunning: Bool { gate.isReached }

    func stop() {
        gate.open()
    }

    func explain(_ request: InsightRequest) -> AsyncStream<InsightUpdate> {
        AsyncStream { continuation in
            let admission = admission, gate = gate
            _ = admission.task(.interactive) {
                await gate.wait()
                continuation.yield(.failed)
                continuation.finish()
            }
        }
    }

    func suggestIdentity(_ evidence: DeviceEvidence) async -> DeviceSuggestion? { nil }
}

/// A model that answers nothing and stops when its stream is cancelled, recording that it was (#588).
final class StoppableInsightService: InsightServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var asked = 0
    private var stopped = 0

    var isAvailable: Bool { true }
    var askedCount: Int { lock.withLock { asked } }
    var stoppedCount: Int { lock.withLock { stopped } }

    func explain(_ request: InsightRequest) -> AsyncStream<InsightUpdate> {
        AsyncStream { continuation in
            lock.withLock { asked += 1 }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock { self?.stopped += 1 }
            }
        }
    }

    func suggestIdentity(_ evidence: DeviceEvidence) async -> DeviceSuggestion? { nil }
}

/// The insight responder shares the companion slot properly (#586 review).
struct CompanionInsightSlotTests {
    /// "At once": well under the responder's 60 s cap, with room for a slow runner (#691).
    @Test("a request cancelled while the model works stops the model and frees the slot at once (#588)")
    func cancelStopsModelAndFreesSlot() async {
        let admission = ModelAdmission()
        let model = StoppableInsightService()
        let responder = CompanionInsightResponder(service: model, admission: admission, timeout: .seconds(60))
        let payload = InsightRequestPayload(requestID: UUID(), request: InsightRequest(subject: "s", facts: ["a"]))
        let reply = Task { await responder.respond(to: payload, authorization: .always) }
        await waitForModel { model.askedCount == 1 }
        let cancelled = ContinuousClock.now
        reply.cancel()
        _ = await reply.value
        #expect(ContinuousClock.now - cancelled < .seconds(30), "not left to the cap")
        #expect(model.stoppedCount == 1)
        #expect(!admission.isCompanionSlotHeld)
        let next = admission.admitCompanion()
        #expect(next != nil, "the next request is admitted at once")
        next.map(admission.release)
    }

    @Test("a timed-out insight request keeps the slot until its model really stops")
    func timeoutHoldsTheSlot() async {
        let admission = ModelAdmission()
        let model = UncooperativeInsightService(admission: admission)
        let responder = CompanionInsightResponder(service: model, admission: admission, timeout: .milliseconds(100))
        let payload = InsightRequestPayload(requestID: UUID(), request: InsightRequest(subject: "s", facts: ["a"]))
        let response = await responder.respond(to: payload, authorization: .always)
        #expect(response.failureReason == .timeout)
        #expect(model.isRunning)
        #expect(admission.isCompanionSlotHeld, "the model is still working: the slot stays taken")
        model.stop()
        await waitForModel { !admission.isCompanionSlotHeld }
        #expect(!admission.isCompanionSlotHeld)
    }
}
