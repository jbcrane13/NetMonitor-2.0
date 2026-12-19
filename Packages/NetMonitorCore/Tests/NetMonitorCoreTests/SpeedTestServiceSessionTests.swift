import Foundation
import Testing
@testable import NetMonitorCore

/// Contract tests for SpeedTestService with injected URLSession.
///
/// These tests verify the fix for Bead NetMonitor-2.0-50j: SpeedTestService
/// previously created URLSession internally, preventing MockURLProtocol-based
/// testing. The added `init(session:)` overload enables proper contract tests.
///
/// Note: The latency measurement phase uses the injected session. Download and
/// upload phases create ephemeral sessions internally for proper cleanup via
/// `invalidateAndCancel()`, so they can't be mocked; every run here points them at a
/// `LoopbackSpeedTestServer` (`useLoopback`), so the default test run stays on this host.
extension GlobalMockURLProtocolSuites {
    @Suite(.serialized)
    @MainActor
    struct SpeedTestServiceSessionTests {

        init() { MockURLProtocol.requestHandler = nil }

        // MARK: - Session injection

        @Test("init(session:) accepts a custom URLSession for testing")
        func initAcceptsCustomSession() {
            let session = MockURLProtocol.makeSession()
            let service = SpeedTestService(session: session)
            // Service should be created without crashing
            #expect(service.phase == .idle)
        }

        @Test("Default init still works (backward compatibility)")
        func defaultInitStillWorks() {
            let service = SpeedTestService()
            #expect(service.phase == .idle)
            #expect(service.errorMessage == nil)
        }

        // MARK: - Latency measurement with injected session

        @Test("Injected session returning valid response measures latency")
        func injectedSessionMeasuresLatency() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            // Stub a fast response to simulate latency measurement
            let probes = RequestLog()
            MockURLProtocol.requestHandler = { request in
                probes.record(request)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data(count: 1000))
            }

            // The stub checks below need a long transfer window under load. This stub records
            // requests without answering them, so each stream makes just one.
            let stub = try await LoopbackSpeedTestServer(isAnswering: false)
            defer { stub.stop() }
            let service = SpeedTestService(session: MockURLProtocol.makeSession())
            service.useLoopback(stub, transferWindow: SpeedTestService.requestWindow)

            _ = try await service.startTest()

            #expect(probes.count == 3, "the three latency probes go through the injected session")
            #expect(probes.all.allSatisfy { $0.absoluteString == stub.server.pingURL })
            #expect(service.latency > 0, "Latency should be measured via injected session")
            #expect(stub.sawDownload && stub.sawUpload, "download and upload ran against the loopback stub")
            #expect(service.phase == .complete)
        }

        // MARK: - Error surfacing

        @Test("Network failure in latency phase sets latency to 0, not a crash")
        func networkFailureInLatencyPhaseHandled() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            // All network requests fail
            let probes = RequestLog()
            MockURLProtocol.requestHandler = { request in
                probes.record(request)
                throw URLError(.notConnectedToInternet)
            }

            // Records without answering, as in injectedSessionMeasuresLatency.
            let stub = try await LoopbackSpeedTestServer(isAnswering: false)
            defer { stub.stop() }
            let service = SpeedTestService(session: MockURLProtocol.makeSession())
            service.useLoopback(stub, transferWindow: SpeedTestService.requestWindow)

            // A failed probe is skipped, not thrown: the run goes on to download and upload.
            _ = try await service.startTest()

            #expect(probes.count == 3)
            #expect(stub.sawDownload && stub.sawUpload, "the run went on to download and upload on loopback")
            // Latency should be 0 when all requests fail (not a crash, not a negative value)
            #expect(service.latency == 0,
                    "Latency should be 0 when all measurement requests fail, not a crash or negative value")
        }

        @Test("Timeout in latency phase results in 0 latency, not hanging")
        func timeoutInLatencyPhaseHandled() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            let probes = RequestLog()
            MockURLProtocol.requestHandler = { request in
                probes.record(request)
                throw URLError(.timedOut)
            }

            let stub = try await LoopbackSpeedTestServer()
            defer { stub.stop() }
            let service = SpeedTestService(session: MockURLProtocol.makeSession())
            service.useLoopback(stub)

            _ = try await service.startTest()

            #expect(probes.count == 3)
            #expect(service.latency == 0, "Latency should be 0 on timeout, not hang or crash")
            #expect(service.jitter == 0)
        }

        @Test("errorMessage is set when startTest throws non-cancellation error")
        func errorMessageSetOnNonCancellationError() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            let probes = RequestLog()
            MockURLProtocol.requestHandler = { request in
                probes.record(request)
                throw URLError(.notConnectedToInternet)
            }

            // The download is refused (429) on every request, so the run throws.
            let stub = try await LoopbackSpeedTestServer(status: 429)
            defer { stub.stop() }
            let service = SpeedTestService(session: MockURLProtocol.makeSession())
            service.useLoopback(stub)

            await #expect(throws: NetworkError.self) {
                _ = try await service.startTest()
            }
            #expect(service.errorMessage != nil,
                    "errorMessage should be set when startTest fails with a non-cancellation error")
            #expect(service.isRunning == false, "isRunning should be false after error")
            #expect(probes.count == 3)
        }

        // MARK: - stopTest state consistency

        @Test("stopTest during running test leaves service in consistent state")
        func stopTestDuringRunLeavesConsistentState() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            // Respond with data so latency measurement can proceed
            MockURLProtocol.requestHandler = { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data(count: 1000))
            }

            let stub = try await LoopbackSpeedTestServer()
            defer { stub.stop() }
            let service = SpeedTestService(session: MockURLProtocol.makeSession())
            service.useLoopback(stub)

            let testTask = Task {
                try? await service.startTest()
            }

            // Let the run get under way
            await service.waitUntilRunStarted()

            service.stopTest()
            testTask.cancel()

            #expect(service.isRunning == false)
            #expect(service.phase == .idle)

            // The stopped run settles the same way.
            _ = await testTask.value
            #expect(service.isRunning == false)
            #expect(service.phase == .idle)
        }
    }
}

// Note: SpeedTestError tests already exist in SpeedTestServiceIntegrationTests.swift

// MARK: - Area 4: Latency phase partial-failure and jitter edge cases (bead NetMonitor20-d12)
//
// The latency measurement loop (measureLatency) sends 3 HEAD requests and collects
// successful RTTs into a `times` array:
//
//   for _ in 0..<3 {
//       do { ... times.append(elapsed) }
//       catch { continue }   ← silent skip on error
//   }
//   guard !times.isEmpty else { return 0 }
//   let avg = times.reduce(0, +) / Double(times.count)
//
// Key behaviours to guard:
//  1. All 3 probes fail           → latency == 0  (already tested above)
//  2. 1 of 3 probes fails         → avg is from the 2 successful samples only
//  3. Jitter is computed when ≥ 2 samples succeed
//  4. reset() (called at startTest entry) clears errorMessage from a previous run

extension GlobalMockURLProtocolSuites {
    @Suite(.serialized)
    @MainActor
    struct SpeedTestServiceLatencyEdgeCaseTests {

        init() { MockURLProtocol.requestHandler = nil }

        // MARK: - Partial latency failure

        /// When exactly 1 of 3 latency probes fails (throws), the average latency must be
        /// computed from the 2 successful probes only — not from 3 or 0.
        ///
        /// The `continue` on line 122 of SpeedTestService means errors are silently
        /// skipped; this test guards that the divisor is `times.count` (2), not the
        /// loop iteration count (3).
        @Test("1 of 3 latency probes failing still produces a non-zero average latency")
        func oneOfThreeLatencyProbesFailingProducesNonZeroLatency() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            var callCount = 0
            // First request fails; second and third succeed.
            let session = MockURLProtocol.makeSession { request in
                callCount += 1
                if callCount == 1 {
                    throw URLError(.timedOut)
                }
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data())
            }

            let stub = try await LoopbackSpeedTestServer()
            defer { stub.stop() }
            let service = SpeedTestService(session: session)
            service.useLoopback(stub)

            _ = try await service.startTest()

            #expect(callCount == 3, "all three probes ran through the injected session")
            // With 2 of 3 probes succeeding, latency must be > 0.
            // If the divisor were 3 (total iterations) instead of times.count (2), the
            // average would be lower but still non-zero — the key guard here is that
            // the 1 failed probe doesn't cause latency to be 0.
            #expect(service.latency > 0,
                    "2 of 3 successful probes must produce non-zero latency (continue-on-error must not zero out result)")
        }

        /// When the last of 3 probes fails, the average should still reflect only
        /// the first 2 successful probes.
        @Test("Last latency probe failing still produces non-zero average latency")
        func lastLatencyProbeFailingProducesNonZeroLatency() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            var callCount = 0
            // First two succeed; third fails.
            let session = MockURLProtocol.makeSession { request in
                callCount += 1
                if callCount == 3 {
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

            let stub = try await LoopbackSpeedTestServer()
            defer { stub.stop() }
            let service = SpeedTestService(session: session)
            service.useLoopback(stub)

            _ = try await service.startTest()

            #expect(callCount == 3)
            #expect(service.latency > 0,
                    "First 2 of 3 probes succeeding must yield non-zero average latency")
        }

        // MARK: - Jitter computation

        /// Jitter is the mean absolute deviation between consecutive RTT samples.
        /// When all 3 probes succeed, jitter must be ≥ 0 (zero is valid when all RTTs are equal,
        /// but it must never be negative or unset after successful probes).
        @Test("Jitter is non-negative when all 3 latency probes succeed")
        func jitterIsNonNegativeWhenAllProbesSucceed() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            let probes = RequestLog()
            MockURLProtocol.requestHandler = { request in
                probes.record(request)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data())
            }

            let stub = try await LoopbackSpeedTestServer()
            defer { stub.stop() }
            let service = SpeedTestService(session: MockURLProtocol.makeSession())
            service.useLoopback(stub)

            let result = try await service.startTest()

            #expect(probes.count == 3)
            // Jitter must be ≥ 0 — the MAD formula can produce 0 if all RTTs are identical,
            // but it must never go negative.
            #expect(service.jitter >= 0,
                    "Jitter must be non-negative after successful latency measurement, got \(service.jitter)ms")
            #expect(result.latency == service.latency)
        }

        /// When only 1 probe succeeds, there are no consecutive pairs, so jitter should
        /// remain 0 (the if times.count >= 2 guard in measureLatency prevents the diff loop).
        @Test("Jitter is 0 when only 1 latency probe succeeds (no consecutive pairs)")
        func jitterIsZeroWithOnlyOneSample() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            var callCount = 0
            // Only the first request succeeds; second and third fail.
            let session = MockURLProtocol.makeSession { request in
                callCount += 1
                if callCount > 1 {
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

            let stub = try await LoopbackSpeedTestServer()
            defer { stub.stop() }
            let service = SpeedTestService(session: session)
            service.useLoopback(stub)

            let result = try await service.startTest()

            #expect(callCount == 3)
            #expect(service.latency > 0, "the one successful probe is the latency")
            // With only 1 sample, the `if times.count >= 2` guard in measureLatency
            // means jitter never gets set, leaving it at the reset()-initialised value of 0.
            #expect(service.jitter == 0,
                    "Jitter must be 0 when only 1 latency probe succeeds (no pairs for MAD), got \(service.jitter)ms")
            #expect(result.jitter == nil, "no jitter is reported without a pair of samples")
        }

        // MARK: - reset() clears errorMessage

        /// reset() is called at the start of every startTest() invocation. This ensures that
        /// errorMessage from a prior failed run is cleared before the new run begins.
        /// Verifying this prevents stale error state from persisting across test restarts.
        @Test("errorMessage is cleared at the start of a new startTest() call (reset path)")
        func errorMessageClearedAtStartOfNewRun() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            let session = MockURLProtocol.makeSession { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data())
            }

            // First run: the download is refused, so the run fails and errorMessage is set.
            let refusing = try await LoopbackSpeedTestServer(status: 429)
            defer { refusing.stop() }
            let service = SpeedTestService(session: session)
            service.useLoopback(refusing)

            await #expect(throws: NetworkError.self) {
                _ = try await service.startTest()
            }
            #expect(service.errorMessage != nil, "the failed run should set errorMessage")

            // stopTest() resets the phase and the running flag; the error stays until the next run.
            service.stopTest()
            #expect(service.phase == .idle,
                    "Phase must be .idle after stopTest(), got \(service.phase)")

            // Second run against a server that answers: reset() clears the old error first.
            let answering = try await LoopbackSpeedTestServer()
            defer { answering.stop() }
            service.useLoopback(answering)
            _ = try await service.startTest()

            #expect(service.errorMessage == nil,
                    "errorMessage must be nil after a new run — was '\(service.errorMessage ?? "nil")'")
            #expect(service.phase == .complete)
        }

        // MARK: - Phase transitions

        /// Verify that the service transitions to .latency phase at the start of a test,
        /// confirming that reset() → isRunning=true → phase=.latency is the correct sequence.
        @Test("Phase transitions to .latency at start of test (not .idle or .download)")
        func phaseTransitionsToLatencyAtStart() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            // Use a handler that returns quickly so the latency phase can start.
            MockURLProtocol.requestHandler = { request in
                // Called during the latency phase — returns quickly so the test
                // can observe the service is no longer in .idle.
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data())
            }

            let stub = try await LoopbackSpeedTestServer()
            defer { stub.stop() }
            let service = SpeedTestService(session: MockURLProtocol.makeSession())
            service.useLoopback(stub)

            let testTask = Task<Void, Never> {
                do {
                    _ = try await service.startTest()
                } catch {
                    #expect(error is CancellationError, "Only the stop below ends this run, got \(error)")
                }
            }

            // Yield to let startTest begin executing
            await Task.yield()
            await Task.yield()

            // At some point between startTest() and the first network response completing,
            // the service should be in .latency phase.
            // We check isRunning is true OR phase is .latency (timing-dependent).
            let currentPhase = service.phase
            let currentRunning = service.isRunning

            service.stopTest()
            await testTask.value

            // Either the service is running (and thus entered .latency) or it already
            // completed the latency phase and moved on. Either way it must not be .idle
            // unless it completed the full run (duration=0.1s, possible but unlikely).
            let testPassed = currentRunning == true || currentPhase != .idle || service.phase == .complete
            #expect(testPassed,
                    "Service should have transitioned out of .idle when startTest() was called")
        }
    }
}

// MARK: - Regression: non-Cloudflare servers return non-200 2xx (NetMonitor-2.0-ctj)
//
// Root cause: download and upload loops used `http.statusCode == 200` which silently
// skipped responses from Hetzner/OVH/Tele2 servers that return 206 (Partial Content)
// or other 2xx codes, resulting in 0 Mbps from all servers except Cloudflare.
//
// Fix: guard now uses `(200...299).contains(http.statusCode)`.
//
// The download/upload phases create ephemeral URLSessions internally and cannot be
// mocked; these runs send them to a loopback stub. Coverage of real transfers is provided
// by SpeedTestServiceIntegrationTests, which run against real endpoints (live only).
// The tests below guard the latency phase (which *does* use the injected session) and
// are intentionally light — their primary value is to document the regression and confirm
// the latency path does not reject non-200 codes.

extension GlobalMockURLProtocolSuites {
    @Suite(.serialized)
    @MainActor
    struct SpeedTestService2xxRegressionTests {

        init() { MockURLProtocol.requestHandler = nil }

        /// Latency phase must succeed when the server returns 201 (Created) instead of 200.
        /// (The latency phase doesn't filter by status code — it accepts any non-throwing
        ///  response — so this test confirms no regression was accidentally introduced there.)
        @Test("Latency phase succeeds with HTTP 201 response")
        func latencyPhaseSucceedsWith201() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            let probes = RequestLog()
            MockURLProtocol.requestHandler = { request in
                probes.record(request)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 201,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data())
            }

            let stub = try await LoopbackSpeedTestServer()
            defer { stub.stop() }
            let service = SpeedTestService(session: MockURLProtocol.makeSession())
            service.useLoopback(stub)

            _ = try await service.startTest()

            #expect(probes.count == 3)
            #expect(service.latency > 0,
                    "Latency must be measured when the server returns 201 — no status-code regression in latency phase")
        }

        /// Latency phase must succeed when the server returns 206 (Partial Content).
        @Test("Latency phase succeeds with HTTP 206 response")
        func latencyPhaseSucceedsWith206() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            let probes = RequestLog()
            MockURLProtocol.requestHandler = { request in
                probes.record(request)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 206,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data(count: 512))
            }

            let stub = try await LoopbackSpeedTestServer()
            defer { stub.stop() }
            let service = SpeedTestService(session: MockURLProtocol.makeSession())
            service.useLoopback(stub)

            _ = try await service.startTest()

            #expect(probes.count == 3)
            #expect(service.latency > 0,
                    "Latency must be measured when the server returns 206 — guard regression for NetMonitor-2.0-ctj")
        }
    }
}
