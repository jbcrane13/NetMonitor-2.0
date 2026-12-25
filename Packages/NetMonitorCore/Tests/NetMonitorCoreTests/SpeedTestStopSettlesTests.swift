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

    /// `nonisolated`, like the mock handlers below (`@Sendable`): MockURLProtocol calls them on a
    /// URL-loading thread, not the main actor this suite runs on.
    nonisolated private static func okResponse(_ request: URLRequest) -> (HTTPURLResponse, Data) {
        // swiftlint:disable:next force_unwrapping
        (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
    }

    @Test("A refused download fails the run: errorMessage set, idle, not running")
    func refusedDownloadSurfacesError() async throws {
        let probes = RequestLog()
        let session = MockURLProtocol.makeSession { @Sendable request in
            probes.record(request)
            return Self.okResponse(request)
        }
        let stub = try await LoopbackSpeedTestServer(status: 429)
        defer { stub.stop() }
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
        // The first probe stays in flight until the test has stopped the run, so the stop always
        // lands during the latency phase, however slowly the runner schedules the test.
        let gate = ProbeGate()
        defer { gate.open() }
        let session = MockURLProtocol.makeSession { @Sendable request in
            gate.enterAndWait()
            return Self.okResponse(request)
        }
        let stub = try await LoopbackSpeedTestServer()
        defer { stub.stop() }
        let service = SpeedTestService(session: session)
        service.useLoopback(stub)

        let run = Task { try await service.startTest() }
        await gate.waitForEntry(timeout: .seconds(5))
        #expect(gate.hasEntered, "a latency probe should be in flight")
        #expect(service.phase == .latency)

        service.stopTest()
        gate.open()
        let outcome = await run.result

        #expect(throws: CancellationError.self) { try outcome.get() }
        #expect(service.phase == .idle)
        #expect(service.isRunning == false)
        #expect(service.errorMessage == nil, "a stop is not an error")
        #expect(service.latency == 0, "the stopped run must not record a latency")
        // The phase check above is what catches a stopped run that goes on to download: it stays
        // in .download. This stub check is secondary: such a run cancels its requests at once, so
        // they may never reach the stub (with the post-latency cancellation check removed, the
        // run reached .download but this check still held, 20 of 20).
        #expect(!stub.sawDownload && !stub.sawUpload, "no download or upload request reached the stub")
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
        let session = MockURLProtocol.makeSession { @Sendable request in
            Self.okResponse(request)
        }
        let stub = try await LoopbackSpeedTestServer()
        defer { stub.stop() }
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
        // Secondary, as in stopDuringLatencySettlesIdle: the phase check below is what catches a
        // stopped run that went on to download.
        #expect(!stub.sawDownload && !stub.sawUpload, "no download or upload request reached the stub")
        #expect(service.phase == .idle || service.phase == .latency, "settles idle, or in the known .latency")
        // Intermittent: if the run reaches its first step before the queued stop runs, the stop
        // lands during the latency phase and the run correctly settles idle.
        withKnownIssue(
            "A stop queued during set-up settles in .latency: startTest() sets the phase before checking cancellation",
            isIntermittent: true
        ) {
            #expect(service.phase == .idle)
        }
    }
}
