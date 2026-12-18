import Foundation
import Observation
import Testing
@testable import NetMonitorCore

/// How a stopped or failed `SpeedTestService` run settles, entirely on this host: latency probes go
/// to a per-session mock and download/upload to `LoopbackSpeedTestServer` (#176 follow-up).
/// Each test awaits the run before checking state, so it sees where the run ends up, not just the
/// state `stopTest()` sets on the spot.
@MainActor
struct SpeedTestStopSettlesTests {

    private static func okResponse(_ request: URLRequest) -> (HTTPURLResponse, Data) {
        // swiftlint:disable:next force_unwrapping
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
    }

    @Test("A refused download fails the run: errorMessage set, idle, not running")
    func refusedDownloadSurfacesError() async throws {
        let probes = RequestLog()
        let session = MockURLProtocol.makeSession { request in
            probes.record(request)
            return Self.okResponse(request)
        }
        let stub = try await LoopbackSpeedTestServer(status: 429)
        let service = SpeedTestService(session: session)
        service.useLoopback(stub)

        let error = await #expect(throws: NetworkError.self) {
            _ = try await service.startTest()
        }
        guard case .serverError? = error else {
            Issue.record("expected NetworkError.serverError, got \(String(describing: error))")
            return
        }

        #expect(service.errorMessage != nil)
        #expect(service.isRunning == false)
        #expect(service.phase == .idle)
        #expect(service.latency > 0, "the latency measured before the refusal is kept")
        #expect(probes.count == 3, "all three latency probes went to the mock")
        #expect(stub.sawDownload, "the download reached the loopback stub")
    }

    @Test("Stopping once a latency probe is in flight settles idle, before any download")
    func stopDuringLatencySettlesIdle() async throws {
        let probeStarted = AsyncFlag()
        let session = MockURLProtocol.makeSession { request in
            probeStarted.set()
            Thread.sleep(forTimeInterval: 0.3) // keeps the run in its latency phase
            return Self.okResponse(request)
        }
        let stub = try await LoopbackSpeedTestServer()
        let service = SpeedTestService(session: session)
        service.useLoopback(stub)

        let run = Task { try await service.startTest() }
        await probeStarted.wait(timeout: .seconds(5))
        #expect(probeStarted.isSet, "a latency probe should be in flight")
        #expect(service.phase == .latency)

        service.stopTest()
        let outcome = await run.result

        #expect(throws: CancellationError.self) { try outcome.get() }
        #expect(service.phase == .idle)
        #expect(service.isRunning == false)
        #expect(service.errorMessage == nil, "a stop is not an error")
        #expect(!stub.sawDownload && !stub.sawUpload, "the stopped run must not go on to download or upload")
    }

    /// Known issue: a stop that lands once `startTest()` has registered its run, but before the
    /// run's first step, cancels the run; the run still sets `.latency`, and a cancelled run
    /// leaves the phase as it is, so the service settles in `.latency` with nothing running.
    /// (`SpeedTestService.startTest()` sets `phase = .latency` before its first cancellation check.)
    /// A stop tapped while `startTest()` is setting up is that case: its main-actor job is queued
    /// ahead of the run's. The test queues the stop from an observation of `isRunning`, which
    /// `startTest()` sets just before it creates the run.
    @Test("A stop queued while a run is being set up settles idle")
    func stopQueuedDuringSetUpSettlesIdle() async throws {
        let session = MockURLProtocol.makeSession { request in
            Self.okResponse(request)
        }
        let stub = try await LoopbackSpeedTestServer()
        let service = SpeedTestService(session: session)
        service.useLoopback(stub)

        withObservationTracking {
            _ = service.isRunning
        } onChange: {
            Task { @MainActor in service.stopTest() }
        }

        let outcome = await Task { try await service.startTest() }.result

        #expect(throws: CancellationError.self) { try outcome.get() }
        #expect(service.isRunning == false)
        #expect(!stub.sawDownload && !stub.sawUpload, "the stopped run must not go on to download or upload")
        #expect(service.phase == .idle || service.phase == .latency, "settles idle, or in the known .latency")
        withKnownIssue("A stop queued during set-up settles in .latency: startTest() sets the phase before checking cancellation") {
            #expect(service.phase == .idle)
        }
    }
}

/// A flag a test can wait on, set from any thread.
private final class AsyncFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.withLock { value }
    }

    func set() {
        lock.withLock { value = true }
    }

    func wait(timeout: Duration) async {
        let deadline = ContinuousClock.now + timeout
        while !isSet, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
