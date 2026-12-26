import Foundation
import NetMonitorCore
import Testing
@testable import NetMonitor_macOS

/// `modelRequest` on a real link (#586): the per-link cap it shares with insight, request IDs,
/// `modelCancel`, and the model frame cap.
@Suite("CompanionService model requests", .serialized)
struct CompanionServiceModelRequestTests {
    private static func modelRequest(_ id: UUID = UUID()) -> CompanionMessage {
        .modelRequest(ModelRequestPayload(requestID: id, input: .rules(text: "tell me if the NAS goes offline")))
    }

    private static func answer(to message: CompanionMessage) -> CompanionMessage? {
        guard case .modelRequest(let request) = message else { return nil }
        return .modelResponse(ModelResponsePayload(requestID: request.requestID, output: .rules(RuleIntentRaw(kind: "deviceOffline"))))
    }

    private static func connect(_ mac: TestMac, identity: CompanionIdentity) async -> TestCompanionPhone {
        let phone = TestCompanionPhone(identity: identity, macPin: mac.pin, port: mac.port)
        await phone.start()
        _ = await phone.firstMessage()
        return phone
    }

    /// Waits until the Mac has handled every frame sent before now: frames on a link are handled
    /// in order, so once a heartbeat sent after them reaches the handler, they have been too.
    private static func drain(_ phone: TestCompanionPhone, _ mac: TestMac) async {
        let before = mac.handled.filter { $0 == "heartbeat" }.count
        phone.send(.heartbeat(HeartbeatPayload()))
        _ = await poll { mac.handled.filter { $0 == "heartbeat" }.count > before }
    }

    private static func modelResponse(_ phone: TestCompanionPhone, timeout: Duration = .seconds(3)) async -> ModelResponsePayload? {
        guard case .modelResponse(let response)? = await phone.message(timeout: timeout, where: {
            if case .modelResponse = $0 {
                true
            } else {
                false
            }
        }) else { return nil }
        return response
    }

    @Test("model requests share the per-link cap with insight: a third running request is answered busy")
    func sharedCap() async throws {
        let identity = CompanionIdentity()
        let mac = try await TestMac.start(paired: [identity.pin])
        defer { mac.stop() }
        let release = AsyncGate()
        await mac.service.setDeferredStartHookForTesting { await release.wait() }
        let phone = await Self.connect(mac, identity: identity)
        phone.send(CompanionServiceAuthTests.insightRequest())
        phone.send(CompanionServiceAuthTests.insightRequest())
        phone.send(Self.modelRequest())
        let busy = await Self.modelResponse(phone)
        #expect(busy?.result(expecting: .rules) == .failure(.busy))
        #expect(await release.waiters == 2)
        await release.open()
    }

    @Test("a request ID already running on the link is dropped")
    func duplicateID() async throws {
        let identity = CompanionIdentity()
        let mac = try await TestMac.start(paired: [identity.pin])
        defer { mac.stop() }
        let release = AsyncGate()
        await mac.service.setDeferredStartHookForTesting { await release.wait() }
        let phone = await Self.connect(mac, identity: identity)
        let id = UUID()
        phone.send(Self.modelRequest(id))
        #expect(await poll { await release.waiters == 1 })
        phone.send(Self.modelRequest(id))
        await Self.drain(phone, mac)
        #expect(await release.waiters == 1, "the duplicate never started")
        await release.open()
        #expect(await poll { mac.handled.contains("modelRequest") })
        await Self.drain(phone, mac)
        #expect(mac.handled.filter { $0 == "modelRequest" }.count == 1)
    }

    @Test("after modelCancel nothing is sent for the request, and its ID can't be reused")
    func cancel() async throws {
        let identity = CompanionIdentity()
        let pause = AsyncGate()
        let mac = try await TestMac.start(paired: [identity.pin], handlerPause: pause) { message, _ in Self.answer(to: message) }
        defer { mac.stop() }
        let phone = await Self.connect(mac, identity: identity)
        let id = UUID()
        phone.send(Self.modelRequest(id))
        #expect(await poll { await pause.waiters > 0 })
        phone.send(.modelCancel(ModelCancelPayload(requestID: id)))
        // The heartbeat reaches the handler (which records it, then pauses) only after the cancel
        // before it was handled.
        await Self.drain(phone, mac)
        await pause.open()
        #expect(await Self.modelResponse(phone, timeout: .milliseconds(600)) == nil, "a cancelled request gets no reply")
        phone.send(Self.modelRequest(id))
        #expect(await Self.modelResponse(phone, timeout: .milliseconds(600)) == nil, "a spent ID is dropped")
        phone.send(Self.modelRequest())
        #expect(await Self.modelResponse(phone)?.result(expecting: .rules) != nil, "a fresh request is answered")
    }

    @Test("a cancel that arrives before its request means the request is dropped")
    func cancelBeforeRequest() async throws {
        let identity = CompanionIdentity()
        let mac = try await TestMac.start(paired: [identity.pin]) { message, _ in Self.answer(to: message) }
        defer { mac.stop() }
        let phone = await Self.connect(mac, identity: identity)
        let id = UUID()
        phone.send(.modelCancel(ModelCancelPayload(requestID: id)))
        phone.send(Self.modelRequest(id))
        #expect(await Self.modelResponse(phone, timeout: .milliseconds(600)) == nil)
        #expect(!mac.handled.contains("modelRequest"))
    }

    @Test("a model request over 16 KiB is answered tooLarge at once, never handled, and the link keeps working")
    func oversizedFrame() async throws {
        let identity = CompanionIdentity()
        let mac = try await TestMac.start(paired: [identity.pin]) { message, _ in Self.answer(to: message) }
        defer { mac.stop() }
        let phone = await Self.connect(mac, identity: identity)
        let big = ModelRequestPayload(requestID: UUID(), input: .rules(text: String(repeating: "a", count: ModelSchema.maximumFrameSize)))
        phone.send(.modelRequest(big))
        let refused = await Self.modelResponse(phone)
        #expect(refused?.requestID == big.requestID)
        #expect(refused?.result(expecting: .rules) == .failure(.tooLarge))
        phone.send(Self.modelRequest())
        let answered = await phone.message(timeout: .seconds(3)) {
            if case .modelResponse(let response) = $0 {
                response.requestID != big.requestID
            } else {
                false
            }
        }
        #expect(answered != nil)
        #expect(mac.handled.filter { $0 == "modelRequest" }.count == 1)
    }

    // MARK: - Insight work when the phone goes (#588)

    private static func insightRequest(_ id: UUID = UUID()) -> CompanionMessage {
        .insightRequest(InsightRequestPayload(requestID: id, request: InsightRequest(subject: "s", facts: ["a"])))
    }

    private static func insightResponse(_ phone: TestCompanionPhone, timeout: Duration = .seconds(3)) async -> InsightResponsePayload? {
        guard case .insightResponse(let response)? = await phone.message(timeout: timeout, where: {
            if case .insightResponse = $0 {
                true
            } else {
                false
            }
        }) else { return nil }
        return response
    }

    /// A Mac whose insight requests go to a real responder with its own admission control, and
    /// whose handler records whether its task was cancelled once the responder returned: a
    /// cancelled task sends nothing.
    private static func insightMac(
        paired pins: [Data], model: StoppingInsightService, admission: ModelAdmission,
        timeout: Duration = CompanionInsightResponder.defaultTimeout, cancelled: Locked<[Bool]>
    ) async throws -> TestMac {
        let responder = CompanionInsightResponder(service: model, admission: admission, timeout: timeout)
        return try await TestMac.start(paired: pins) { message, authorization in
            guard case .insightRequest(let payload) = message else { return nil }
            let response = await responder.respond(to: payload, authorization: authorization)
            let wasCancelled = Task.isCancelled
            cancelled.with { $0.append(wasCancelled) }
            return .insightResponse(response)
        }
    }

    @Test("a phone that drops mid-insight stops the Mac's model at once, frees the slot, and gets nothing sent (#588)")
    func dropStopsInsight() async throws {
        let identity = CompanionIdentity()
        let model = StoppingInsightService()
        let admission = ModelAdmission()
        let cancelled = Locked<[Bool]>([])
        let mac = try await Self.insightMac(paired: [identity.pin], model: model, admission: admission, cancelled: cancelled)
        defer { mac.stop() }
        let phone = await Self.connect(mac, identity: identity)
        phone.send(Self.insightRequest())
        #expect(await poll { model.askedCount == 1 })
        #expect(admission.isCompanionSlotHeld)

        phone.disconnect()

        #expect(await poll(timeout: .seconds(2)) { model.stoppedCount == 1 }, "the model stops, not after the 20 s cap")
        #expect(await poll(timeout: .seconds(2)) { !admission.isCompanionSlotHeld })
        let next = admission.admitCompanion()
        #expect(next != nil, "the next request is admitted at once")
        next.map(admission.release)
        #expect(await poll { cancelled.with { $0 } == [true] }, "the handler's task was cancelled, so its reply is never sent")
    }

    @Test("phone A dropping doesn't cancel phone B's insight request (#588)")
    func dropLeavesOtherPhone() async throws {
        let phoneA = CompanionIdentity(), phoneB = CompanionIdentity()
        let release = AsyncGate()
        let outcomes = Locked<[UUID: Bool]>([:])
        let mac = try await TestMac.start(
            paired: [phoneA.pin, phoneB.pin], limits: TestMac.stallTolerantLimits, listenerTimeout: stallTolerance
        ) { message, _ in
            guard case .insightRequest(let payload) = message else { return nil }
            await release.wait()
            let wasCancelled = Task.isCancelled
            outcomes.with { $0[payload.requestID] = wasCancelled }
            return .insightResponse(InsightResponsePayload(requestID: payload.requestID, answer: "SSH is open."))
        }
        defer {
            Task { await release.open() }
            mac.stop()
        }
        let first = TestCompanionPhone(identity: phoneA, macPin: mac.pin, port: mac.port)
        let second = TestCompanionPhone(identity: phoneB, macPin: mac.pin, port: mac.port)
        try await first.startAndRequireHello(.paired)
        try await second.startAndRequireHello(.paired)
        let idA = UUID(), idB = UUID()
        first.send(Self.insightRequest(idA))
        second.send(Self.insightRequest(idB))
        try #require(await poll(timeout: stallTolerance) { await release.waiters == 2 })

        first.disconnect()
        try #require(await poll(timeout: stallTolerance) { await mac.service.linkCountForTesting == 1 })
        await release.open()

        #expect(await Self.insightResponse(second, timeout: stallTolerance)?.requestID == idB)
        try #require(await poll(timeout: stallTolerance) { outcomes.with { $0.count } == 2 })
        #expect(outcomes.with { $0[idA] } == true)
        #expect(outcomes.with { $0[idB] } == false)
    }

    @Test("a modelCancel for an insight request stops the Mac's model, frees the slot, and nothing is sent (#588)")
    func cancelStopsInsight() async throws {
        let identity = CompanionIdentity()
        let model = StoppingInsightService()
        let admission = ModelAdmission()
        let cancelled = Locked<[Bool]>([])
        let mac = try await Self.insightMac(paired: [identity.pin], model: model, admission: admission, cancelled: cancelled)
        defer { mac.stop() }
        let phone = await Self.connect(mac, identity: identity)
        let id = UUID()
        phone.send(Self.insightRequest(id))
        #expect(await poll { model.askedCount == 1 })

        phone.send(.modelCancel(ModelCancelPayload(requestID: id)))

        #expect(await poll(timeout: .seconds(2)) { model.stoppedCount == 1 }, "the model stops, not after the 20 s cap")
        #expect(await poll(timeout: .seconds(2)) { !admission.isCompanionSlotHeld })
        #expect(await poll { cancelled.with { $0 } == [true] })
        #expect(await Self.insightResponse(phone, timeout: .milliseconds(600)) == nil, "a cancelled request gets no reply")
        phone.send(Self.insightRequest(id))
        await Self.drain(phone, mac)
        #expect(model.askedCount == 1, "a spent ID is dropped")
    }

    @Test("a phone that stays connected still gets the timeout reply at the Mac's cap (#588)")
    func capStillBounds() async throws {
        let identity = CompanionIdentity()
        let model = StoppingInsightService()
        let admission = ModelAdmission()
        let cancelled = Locked<[Bool]>([])
        let mac = try await Self.insightMac(
            paired: [identity.pin], model: model, admission: admission, timeout: .milliseconds(300), cancelled: cancelled
        )
        defer { mac.stop() }
        let phone = await Self.connect(mac, identity: identity)
        let id = UUID()
        phone.send(Self.insightRequest(id))

        let reply = await Self.insightResponse(phone)
        #expect(reply?.requestID == id)
        #expect(reply?.failureReason == .timeout)
        #expect(await poll { model.stoppedCount == 1 && !admission.isCompanionSlotHeld })
    }
}

/// A model that answers nothing and stops when its stream is cancelled, recording that it was (#588).
final class StoppingInsightService: InsightServiceProtocol, @unchecked Sendable {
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
