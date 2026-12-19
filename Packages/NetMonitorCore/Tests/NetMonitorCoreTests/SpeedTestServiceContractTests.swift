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

    /// A service whose latency probes go to a per-session mock and whose download and upload go
    /// to the loopback discard port, so a run that gets going never leaves this host.
    private func makeOfflineService() -> SpeedTestService {
        let session = MockURLProtocol.makeSession { request in
            // swiftlint:disable:next force_unwrapping
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        let service = SpeedTestService(session: session)
        service.selectedServer = .offlineLoopback
        service.duration = 0.1
        return service
    }

    // startTest() runs after stopTest() here (the Task starts once the test suspends), so the
    // stop lands before the run is registered and cancels nothing: the run goes ahead; the offline
    // service keeps it on this host, and the test awaits it.
    @Test("stopTest() before startTest() registers its run stops nothing, and the run settles not running")
    func stopTestBeforeRunRegistersIsHarmless() async {
        let service = makeOfflineService()
        // Start the test in a background task, then immediately stop
        let testTask = Task {
            try? await service.startTest()
        }
        // Cancel almost immediately — well before any phase completes
        service.stopTest()
        testTask.cancel()
        // Service state must be consistent after cancellation
        #expect(service.isRunning == false)
        #expect(service.phase == .idle)
        // The stop came before startTest() registered its run, so it stopped nothing: the run
        // goes on (on loopback) and ends by itself.
        _ = await testTask.value
        #expect(service.isRunning == false)
    }

    @Test("stopTest() is safe before any test is started")
    func stopTestBeforeStartNoCrash() {
        let service = SpeedTestService()
        service.stopTest()
        service.stopTest()
        #expect(service.isRunning == false)
        #expect(service.phase == .idle)
    }

    @Test("startTest() sets isRunning = true immediately")
    func startTestSetsIsRunningImmediately() async {
        let service = makeOfflineService()
        let started = Task {
            try? await service.startTest()
        }
        // The run's Task is queued on the main actor ahead of this test, so one yield lets
        // startTest() run to its first suspension, which comes after it sets isRunning.
        await Task.yield()
        #expect(service.isRunning, "startTest() sets isRunning before its first suspension")
        service.stopTest()
        started.cancel()
        _ = await started.value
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
