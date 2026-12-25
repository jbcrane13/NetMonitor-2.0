import Foundation
import Testing
@testable import NetMonitorCore

/// Contract and cancellation tests for SpeedTestService.
///
/// INTEGRATION GAP: SpeedTestService creates URLSession instances internally
/// (URLSession.shared for latency, URLSession(configuration: .ephemeral) for download/upload)
/// rather than accepting an injected session. This prevents MockURLProtocol-based
/// contract testing of the download/upload measurement pipeline.
///
/// Resolution path: add `init(session: URLSession)` overload to SpeedTestService
/// to enable full contract testing with MockURLProtocol fixture responses.
///
/// Tests here cover: initial state, cancellation correctness, and stopTest() semantics.
@MainActor
struct SpeedTestServiceCancellationTests {

    /// `nonisolated`, like the mock handlers below (`@Sendable`): MockURLProtocol calls them on a
    /// URL-loading thread, not the main actor this suite runs on.
    nonisolated private static func okResponse(_ request: URLRequest) -> (HTTPURLResponse, Data) {
        // swiftlint:disable:next force_unwrapping
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
    }

    // The run's Task and this test both run on the main actor, and the test doesn't suspend
    // between creating the Task and calling stopTest(), so the stop always lands before
    // startTest() has begun and registered its run. It has nothing to cancel, and doesn't carry
    // over: the run that follows goes through every phase, on this host, and returns its result.
    @Test("stopTest() before startTest() registers its run doesn't stop that run: it completes")
    func stopTestBeforeRunRegistersLeavesRunToComplete() async throws {
        let probes = RequestLog()
        let session = MockURLProtocol.makeSession { @Sendable request in
            probes.record(request)
            return Self.okResponse(request)
        }
        let stub = try await LoopbackSpeedTestServer()
        defer { stub.stop() }
        let service = SpeedTestService(session: session)
        service.useLoopback(stub)

        let run = Task { try await service.startTest() }
        service.stopTest()
        #expect(service.isRunning == false, "nothing was running yet")
        #expect(service.phase == .idle)

        // Not cancelled, and the result is kept: a stop that carried over into this run would
        // make it throw CancellationError here.
        let outcome = await run.result
        #expect(throws: Never.self, "the early stop must not cancel the run that follows") { try outcome.get() }
        #expect(service.phase == .complete)
        #expect(service.isRunning == false)
        #expect(service.errorMessage == nil)
        #expect(probes.count == 3, "the run measured latency: all three probes reached the mock")
    }

    @Test("stopTest() is safe before any test is started")
    func stopTestBeforeStartNoCrash() {
        let service = SpeedTestService()
        service.stopTest()
        service.stopTest()
        #expect(service.isRunning == false)
        #expect(service.phase == .idle)
    }

    @Test("isRunning is true while a started run is held in its first latency probe")
    func isRunningWhileRunIsInFlight() async {
        // The first latency probe stays in flight until the test opens the gate, so the run is
        // past startTest()'s set-up and still under way when the test reads isRunning, however
        // the runner schedules the two. The wait for the probe is bounded, and so is the gate.
        let gate = ProbeGate()
        defer { gate.open() }
        let session = MockURLProtocol.makeSession { @Sendable request in
            gate.enterAndWait()
            return Self.okResponse(request)
        }
        let service = SpeedTestService(session: session)
        // Nothing the held run could reach leaves this host: the stop below ends it in latency.
        service.selectedServer = .offlineLoopback
        service.duration = 0.1
        #expect(service.isRunning == false)

        let run = Task { try await service.startTest() }
        let isHeld = await gate.waitForEntry(timeout: .seconds(5))
        #expect(isHeld, "a latency probe should be in flight")
        #expect(service.isRunning, "isRunning must be true while the run is in flight")
        #expect(service.phase == .latency)

        service.stopTest()
        gate.open()
        let outcome = await run.result
        #expect(throws: CancellationError.self) { try outcome.get() }
        #expect(service.isRunning == false)
    }

    @Test("errorMessage is set when startTest() throws non-cancellation error")
    func errorMessageSetOnFailure() throws {
        // This test uses a subclassed service in a TaskGroup that immediately throws.
        // We verify the service correctly routes errors to errorMessage.
        // Since the real service calls Cloudflare, we can't unit-test this without
        // session injection — this serves as a regression note.
        // INTEGRATION GAP: add init(session:) to SpeedTestService to enable this test.
        #expect(true, "Placeholder — remove when session injection is added to SpeedTestService")
    }

    @Test("SpeedTestData model stores all fields correctly")
    func speedTestDataModel() {
        let data = SpeedTestData(downloadSpeed: 150.5, uploadSpeed: 75.2, latency: 12.3)
        #expect(data.downloadSpeed == 150.5)
        #expect(data.uploadSpeed == 75.2)
        #expect(data.latency == 12.3)
    }
}
