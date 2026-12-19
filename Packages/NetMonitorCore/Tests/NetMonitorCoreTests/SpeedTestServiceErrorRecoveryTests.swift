import Foundation
import Testing
@testable import NetMonitorCore

/// Error recovery tests for SpeedTestService (GitHub issue #176).
///
/// These tests verify that the service recovers gracefully from errors,
/// cancellation, and rapid state transitions. They cover:
/// - CancellationError vs non-cancellation error handling
/// - Service reusability after errors
/// - State consistency after stopTest()
/// - Rapid stopTest/startTest cycling
/// - Latency result preservation when later phases fail
/// - errorMessage clearing across runs
///
/// Latency probes go through the injected (mocked) session; download and upload go to a
/// `LoopbackSpeedTestServer`, which answers 200, or 429 where a test needs the run to fail.
extension GlobalMockURLProtocolSuites {
    @Suite(.serialized)
    @MainActor
    struct SpeedTestServiceErrorRecoveryTests {

        init() { MockURLProtocol.requestHandler = nil }

        // MARK: - Cancellation vs non-cancellation error handling

        /// When a test is cancelled (CancellationError), the service must NOT set
        /// errorMessage — cancellation is a user-initiated action, not a failure.
        @Test("CancellationError does NOT set errorMessage")
        func cancellationErrorDoesNotSetErrorMessage() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            MockURLProtocol.requestHandler = { request in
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
                _ = try? await service.startTest()
            }

            // Let the run get under way, then cancel it
            await service.waitUntilRunStarted()
            testTask.cancel()
            service.stopTest()

            #expect(service.errorMessage == nil,
                    "CancellationError should not set errorMessage, got \(service.errorMessage ?? "nil")")
            #expect(service.phase == .idle,
                    "Phase should be .idle after cancellation, got \(service.phase)")
            #expect(service.isRunning == false,
                    "isRunning should be false after cancellation")

            // The cancelled run settles without an error.
            await testTask.value
            #expect(service.errorMessage == nil)
            #expect(service.phase == .idle)
            #expect(service.isRunning == false)
        }

        /// When startTest throws a non-cancellation error, errorMessage must be set.
        /// The loopback stub refuses every download (429), which the service reports as
        /// `NetworkError.serverError`.
        @Test("Non-cancellation error DOES set errorMessage")
        func nonCancellationErrorSetsErrorMessage() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            // Make all requests via the injected session fail
            let probes = RequestLog()
            MockURLProtocol.requestHandler = { request in
                probes.record(request)
                throw URLError(.notConnectedToInternet)
            }

            let stub = try await LoopbackSpeedTestServer(status: 429)
            defer { stub.stop() }
            let service = SpeedTestService(session: MockURLProtocol.makeSession())
            service.useLoopback(stub)

            await #expect(throws: NetworkError.self) {
                _ = try await service.startTest()
            }
            #expect(service.errorMessage != nil,
                    "Non-cancellation error should set errorMessage, got \(service.errorMessage ?? "nil")")
            #expect(service.isRunning == false,
                    "isRunning should be false after error")
            #expect(service.phase == .idle)
            #expect(probes.count == 3)
        }

        // MARK: - Service reusability after error

        /// After a failed run and stopTest(), the service should accept a new
        /// startTest() call without issues — reset() clears stale state.
        @Test("Service can be reused after error")
        func serviceCanBeReusedAfterError() async throws {
            let session = MockURLProtocol.makeSession { request in
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data())
            }

            // First run: every download is refused, so the run fails.
            let refusing = try await LoopbackSpeedTestServer(status: 429)
            defer { refusing.stop() }
            let service = SpeedTestService(session: session)
            service.useLoopback(refusing)

            await #expect(throws: NetworkError.self) {
                _ = try await service.startTest()
            }
            #expect(service.errorMessage != nil)

            // Clean up the failed run
            service.stopTest()
            #expect(service.isRunning == false, "isRunning should be false after stopTest()")
            #expect(service.phase == .idle, "Phase should be .idle after stopTest()")

            // Second run on the same service, against a server that answers.
            let answering = try await LoopbackSpeedTestServer()
            defer { answering.stop() }
            service.useLoopback(answering)
            let result = try await service.startTest()

            #expect(service.phase == .complete)
            #expect(result.latency > 0,
                    "Latency should be measured on reused service after error recovery")
            #expect(service.errorMessage == nil,
                    "errorMessage should be nil after successful reset and new run")
        }

        // MARK: - stopTest state reset

        /// stopTest() cancels the current task and resets operational state
        /// (isRunning, phase). Property values from the last run (latency,
        /// downloadSpeed, etc.) are retained until reset() is called at the
        /// start of the next startTest() invocation.
        @Test("stopTest resets operational state; reset() clears measured values on next run")
        func stopTestResetsState() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            MockURLProtocol.requestHandler = { request in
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

            _ = try await service.startTest()
            #expect(service.phase == .complete)
            let firstLatency = service.latency
            #expect(firstLatency > 0)

            // Now call stopTest() and verify operational state is reset
            service.stopTest()

            #expect(service.isRunning == false,
                    "isRunning must be false after stopTest()")
            #expect(service.phase == .idle,
                    "phase must be .idle after stopTest()")
            #expect(service.latency == firstLatency, "stopTest() keeps the measured values")

            // Start a new run — reset() is called internally, clearing all measured values
            _ = try await service.startTest()

            // After the second run, all values should be fresh (reset was called)
            #expect(service.errorMessage == nil,
                    "errorMessage should be nil at start of new run (reset clears it)")
            #expect(service.phase == .complete)
        }

        // MARK: - Rapid stopTest/startTest cycling

        /// Rapidly alternating between stopTest() and startTest() must not crash
        /// or leave the service in an inconsistent state.
        @Test("Rapid stopTest/startTest cycle doesn't crash")
        func rapidStopStartCycleDoesntCrash() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            MockURLProtocol.requestHandler = { request in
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

            // First start
            let task1 = Task<Void, Never> {
                _ = try? await service.startTest()
            }

            // Immediately stop
            try await Task.sleep(for: .milliseconds(10))
            service.stopTest()
            task1.cancel()

            // Immediately start again
            let task2 = Task<Void, Never> {
                _ = try? await service.startTest()
            }

            // Stop again
            try await Task.sleep(for: .milliseconds(10))
            service.stopTest()
            task2.cancel()

            // Verify the service is in a consistent state after rapid cycling
            #expect(service.isRunning == false,
                    "isRunning should be false after rapid stop/start cycling")
            #expect(service.phase == .idle,
                    "phase should be .idle after rapid stop/start cycling")
            #expect(service.errorMessage == nil,
                    "errorMessage should be nil — no non-cancellation errors expected")

            // Both stopped runs settle without an error.
            await task1.value
            await task2.value
            #expect(service.isRunning == false)
            #expect(service.errorMessage == nil)
        }

        // MARK: - Latency preservation when later phases fail

        /// When the latency phase succeeds but the download phase fails (every download
        /// request refused), the measured latency should still be available — later-phase
        /// failures must not corrupt earlier results.
        @Test("Error in download phase doesn't corrupt latency result")
        func downloadErrorDoesntCorruptLatencyResult() async throws {
            defer { MockURLProtocol.requestHandler = nil }

            // Latency phase succeeds (injected session returns 200)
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

            let stub = try await LoopbackSpeedTestServer(status: 429)
            defer { stub.stop() }
            let service = SpeedTestService(session: MockURLProtocol.makeSession())
            service.useLoopback(stub)

            await #expect(throws: NetworkError.self) {
                _ = try await service.startTest()
            }

            // Latency was measured via the injected session — it must be preserved
            // even though the download phase failed.
            #expect(probes.count == 3)
            #expect(service.latency > 0,
                    "Latency must still be measured even when download phase fails, got \(service.latency)")
            #expect(service.downloadSpeed == 0)
        }

        // MARK: - errorMessage clearing across runs

        /// reset() (called at the start of each startTest()) must clear errorMessage
        /// from a previous run so that stale errors don't persist.
        @Test("reset() clears errorMessage from previous run")
        func resetClearsErrorMessageFromPreviousRun() async throws {
            // Latency probes fail throughout; only the download server changes between runs.
            let probes = RequestLog()
            let errorSession = MockURLProtocol.makeSession { request in
                probes.record(request)
                throw URLError(.notConnectedToInternet)
            }

            // First run: every download is refused, so errorMessage is set.
            let refusing = try await LoopbackSpeedTestServer(status: 429)
            defer { refusing.stop() }
            let service = SpeedTestService(session: errorSession)
            service.useLoopback(refusing)

            await #expect(throws: NetworkError.self) {
                _ = try await service.startTest()
            }
            #expect(service.errorMessage != nil)

            // Clean up the first run
            service.stopTest()

            // Now start a new run on the same service — reset() is called
            // at the start of startTest(), which must clear the errorMessage
            let answering = try await LoopbackSpeedTestServer()
            defer { answering.stop() }
            service.useLoopback(answering)
            _ = try await service.startTest()

            // After starting a new run (which calls reset()), errorMessage must be nil
            #expect(probes.count == 6, "both runs sent their three probes to the mock")
            #expect(service.errorMessage == nil,
                    "errorMessage must be nil after reset() at the start of a new run, got \(service.errorMessage ?? "nil")")
        }
    }
}
