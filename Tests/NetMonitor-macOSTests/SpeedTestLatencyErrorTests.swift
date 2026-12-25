import Testing
import Foundation
import NetMonitorCore

/// Tests for SpeedTestService latency measurement error handling.
///
/// SpeedTestService.measureLatency() uses three HEAD-request probes to a speed test
/// server. When all probes fail (network error, timeout, refused connection), the service
/// must return 0.0 (not crash) and expose the error via errorMessage or jitter = 0.
///
/// These tests use MockURLProtocol session injection to simulate failures without
/// hitting the real network.
@MainActor
struct SpeedTestLatencyErrorTests {

    // MARK: - Helpers

    /// Creates a SpeedTestService wired to a session that always throws the given error.
    private func makeFailingService(error: Error = URLError(.notConnectedToInternet)) -> SpeedTestService {
        let session = MockURLProtocol.makeSession { _ in
            throw error
        }
        return SpeedTestService(session: session)
    }

    /// Runs the latency phase against a session that answers every request with `statusCode`, and
    /// checks that all three probes were answered and gave a latency, as any answer does.
    private func expectLatencyMeasured(whenEveryProbeGets statusCode: Int) async {
        let probes = RequestMethods()
        let session = MockURLProtocol.makeSession { request in
            probes.append(request.httpMethod)
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://speed.cloudflare.com")!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data())
        }
        let service = SpeedTestService(session: session)
        service.useOfflineLoopbackServer()
        let testTask = Task<Void, Never> {
            _ = try? await service.startTest()
        }
        // Set once the service has processed the last probe.
        await waitUntil { service.latency > 0 }
        #expect(probes.all == ["HEAD", "HEAD", "HEAD"])
        #expect(service.latency > 0)

        service.stopTest()
        testTask.cancel()
        // Let the stopped run finish here (on loopback) rather than in a later test.
        await testTask.value
        #expect(service.isRunning == false)
        #expect(service.phase == .idle)
        #expect(service.latency > 0, "stopping keeps the measured latency")
    }

    // MARK: - All-probes-fail path

    @Test("All latency probes fail: jitter stays at 0 (no crash)")
    func allProbesFailJitterIsZero() async {
        let service = makeFailingService()
        service.useOfflineLoopbackServer()
        // Start then immediately stop so only the latency phase matters.
        let testTask = Task<Void, Never> {
            // startTest() runs latency then download then upload.
            // We only care that it doesn't crash; stop it after starting.
            _ = try? await service.startTest()
        }
        // Brief yield to allow the task to begin
        await Task.yield()
        service.stopTest()
        testTask.cancel()

        // jitter is only updated when there are >= 2 successful probes.
        // With zero successful probes it stays at the initial value of 0.
        #expect(service.jitter == 0.0)
        // Let the stopped run finish here (on loopback) rather than in a later test.
        await testTask.value
    }

    // The stop lands once the run has started, so the run settles where stopTest() leaves it.
    // A stop in the window before the run's first step settles in .latency: a known issue,
    // reproduced in NetMonitorCore's SpeedTestStopSettlesTests.
    @Test("Network error on all probes: isRunning becomes false after stopTest")
    func networkErrorLeavesServiceConsistent() async {
        let service = makeFailingService(error: URLError(.timedOut))
        service.useOfflineLoopbackServer()
        let testTask = Task<Void, Never> {
            _ = try? await service.startTest()
        }
        await waitUntil { service.phase != .idle }
        #expect(service.phase != .idle, "the run should have started")
        service.stopTest()
        testTask.cancel()

        #expect(service.isRunning == false)
        #expect(service.phase == .idle)
        // Let the stopped run finish here (on loopback) rather than in a later test, then check
        // where it settled.
        await testTask.value
        #expect(service.isRunning == false)
        #expect(service.phase == .idle)
        #expect(service.errorMessage == nil, "a stop is not an error")
    }

    @Test("stopTest() before any probe completes: state is idle and phase is idle")
    func stopBeforeAnyProbeCompletesStateIsIdle() {
        let service = makeFailingService()
        service.stopTest()
        service.stopTest() // second call must be a no-op
        #expect(service.isRunning == false)
        #expect(service.phase == .idle)
    }

    // MARK: - HTTP error responses

    @Test("HTTP 503 on all probes: the latency is still measured, and a stop leaves the service idle")
    func http503OnAllProbesStillMeasuresLatency() async {
        await expectLatencyMeasured(whenEveryProbeGets: 503)
    }

    @Test("HTTP 404 on all probes: the latency is still measured, and a stop leaves the service idle")
    func http404OnAllProbesStillMeasuresLatency() async {
        await expectLatencyMeasured(whenEveryProbeGets: 404)
    }

    // MARK: - Cancellation during latency phase

    // Cancelling the caller's task alone doesn't stop the run (startTest() awaits its own
    // unstructured task); stopTest() does. The caller here does both while the first latency
    // probe is held in flight, so the stop always lands in the latency phase, and the run must
    // end in CancellationError without a latency, not finish normally. The run is on loopback
    // either way.
    @Test("Caller cancel plus stopTest() during an in-flight latency probe: the run is cancelled and ends idle")
    func cancelAndStopDuringInFlightLatencyProbeEndsIdle() async {
        let gate = ProbeGate()
        defer { gate.open() }
        let session = MockURLProtocol.makeSession { request in
            gate.enterAndWait()
            let response = HTTPURLResponse(url: request.url ?? URL(string: "http://127.0.0.1:9/")!,
                                           statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }
        let service = SpeedTestService(session: session)
        service.useOfflineLoopbackServer()
        let testTask = Task<Result<SpeedTestData, Error>, Never> {
            do {
                return try await .success(service.startTest())
            } catch {
                return .failure(error)
            }
        }
        await gate.waitForEntry(timeout: .seconds(5))
        #expect(gate.hasEntered, "a latency probe should be in flight")
        #expect(service.phase == .latency)

        testTask.cancel()
        service.stopTest()
        gate.open()
        let outcome = await testTask.value

        #expect(throws: CancellationError.self) { try outcome.get() }
        #expect(service.phase == .idle)
        #expect(service.isRunning == false)
        #expect(service.errorMessage == nil, "a stop is not an error")
        #expect(service.latency == 0, "the cancelled run must not record a latency")
    }

    // MARK: - Partial failure (1 of 3 probes fails)

    @Test("Partial probe failure: service still returns a latency result")
    func partialProbeFailureStillReturnsResult() async {
        var callCount = 0
        let session = MockURLProtocol.makeSession { request in
            callCount += 1
            // First probe fails, 2nd and 3rd succeed
            if callCount == 1 {
                throw URLError(.notConnectedToInternet)
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data())
        }
        let service = SpeedTestService(session: session)
        service.useOfflineLoopbackServer()

        let testTask = Task<Void, Never> {
            _ = try? await service.startTest()
        }
        // Wait for latency phase to finish (2 successful probes should produce a non-zero latency)
        await waitUntil { service.latency > 0 }
        service.stopTest()
        testTask.cancel()

        // Key invariant: no crash and state is consistent.
        #expect(service.isRunning == false)
        await testTask.value
        #expect(callCount == 3, "all three probes went to the stubbed session")
        #expect(service.latency > 0, "two successful probes give a latency")
        #expect(service.isRunning == false)
    }
}

/// The HTTP methods a mocked session was asked for, in order.
private final class RequestMethods: @unchecked Sendable {
    private let lock = NSLock()
    private var methods: [String?] = []
    var all: [String?] { lock.withLock { methods } }
    func append(_ method: String?) { lock.withLock { methods.append(method) } }
}

/// Polls `condition` on the main actor until it holds or `timeout` passes.
@MainActor
private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
}

/// Holds a mocked probe in flight until the test opens it. The probe runs on a URL-loading
/// thread, so it blocks there, bounded by `timeout` so a failed test can't hang the runner.
/// Once open, every later probe passes straight through.
private final class ProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var entered = false
    private var isOpen = false

    var hasEntered: Bool {
        lock.withLock { entered }
    }

    func enterAndWait(timeout: TimeInterval = 10) {
        let alreadyOpen = lock.withLock {
            entered = true
            return isOpen
        }
        guard !alreadyOpen else { return }
        if semaphore.wait(timeout: .now() + timeout) == .success {
            semaphore.signal() // pass the release on to any other waiting probe
        }
    }

    func open() {
        let wasOpen = lock.withLock {
            defer { isOpen = true }
            return isOpen
        }
        if !wasOpen { semaphore.signal() }
    }

    func waitForEntry(timeout: Duration) async {
        let deadline = ContinuousClock.now + timeout
        while !hasEntered, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
private extension SpeedTestService {
    /// If `stopTest()` runs before `startTest()` has registered its run, nothing is cancelled and
    /// the run goes on to download and upload, which build their own sessions (not the injected
    /// one). This points every phase at the loopback discard port with 0.1 s phases, so such a run
    /// fails on this host instead of reaching Cloudflare.
    func useOfflineLoopbackServer() {
        selectedServer = SpeedTestServer(
            id: "test-loopback",
            name: "Loopback (test)",
            location: "This host",
            downloadURL: "http://127.0.0.1:9/__down",
            uploadURL: "http://127.0.0.1:9/__up",
            pingURL: "http://127.0.0.1:9/"
        )
        duration = 0.1
    }
}
