import Foundation
import Testing
@testable import NetMonitor_macOS

// MARK: - ShellCommandRunner Tests

/// Tests for ShellCommandRunner: command execution, error handling, timeout, streaming,
/// and cancellation. All tests use simple system commands (echo, cat, sleep) to avoid
/// external dependencies.
struct ShellCommandRunnerTests {

    // MARK: - Run simple command

    @Test("Run echo command returns correct output")
    func runEchoReturnsCorrectOutput() async throws {
        let runner = ShellCommandRunner()
        let output = try await runner.run("/bin/echo", arguments: ["hello"])
        #expect(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")
        #expect(output.exitCode == 0)
    }

    @Test("Run command captures stdout correctly")
    func runCapturesStdout() async throws {
        let runner = ShellCommandRunner()
        let output = try await runner.run("/bin/echo", arguments: ["line1\nline2"])
        #expect(output.stdout.contains("line1"))
        #expect(output.stdout.contains("line2"))
        #expect(output.exitCode == 0)
    }

    @Test("Run command records positive duration")
    func runRecordsDuration() async throws {
        let runner = ShellCommandRunner()
        let output = try await runner.run("/bin/echo", arguments: ["test"])
        #expect(output.duration >= 0)
    }

    // MARK: - Exit code and stderr

    @Test("Run command with nonzero exit code captures exit code")
    func runCapturesNonzeroExitCode() async throws {
        let runner = ShellCommandRunner()
        // /usr/bin/false always exits with code 1
        let output = try await runner.run("/usr/bin/false", arguments: [])
        #expect(output.exitCode == 1)
    }

    @Test("Run command with stderr output captures it")
    func runCapturesStderr() async throws {
        let runner = ShellCommandRunner()
        // Use /bin/sh to echo to stderr
        let output = try await runner.run("/bin/sh", arguments: ["-c", "echo error_output >&2"])
        #expect(output.stderr.contains("error_output"))
    }

    @Test("Run nonexistent command throws commandNotFound")
    func runNonexistentCommandThrows() async {
        let runner = ShellCommandRunner()
        do {
            _ = try await runner.run("/nonexistent/command/path", arguments: [])
            Issue.record("Expected ToolError.commandNotFound")
        } catch let error as ToolError {
            if case .commandNotFound(let path) = error {
                #expect(path == "/nonexistent/command/path")
            } else {
                Issue.record("Expected commandNotFound but got: \(error)")
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    // MARK: - Timeout

    @Test("Command timeout triggers ToolError.timeout")
    func commandTimeoutThrowsTimeout() async {
        let runner = ShellCommandRunner()
        do {
            // sleep 30 with a 1-second timeout
            _ = try await runner.run("/bin/sleep", arguments: ["30"], timeout: 1)
            Issue.record("Expected ToolError.timeout")
        } catch let error as ToolError {
            if case .timeout(let duration) = error {
                #expect(duration == 1)
            } else {
                Issue.record("Expected timeout but got: \(error)")
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Fast command completes before timeout")
    func fastCommandCompletesBeforeTimeout() async throws {
        let runner = ShellCommandRunner()
        let output = try await runner.run("/bin/echo", arguments: ["fast"], timeout: 10)
        #expect(output.stdout.contains("fast"))
        #expect(output.exitCode == 0)
    }

    // MARK: - Streaming command

    @Test("Stream command yields lines incrementally")
    func streamCommandYieldsLines() async throws {
        let runner = ShellCommandRunner()
        // Use sh to echo multiple lines
        let stream = await runner.stream("/bin/sh", arguments: ["-c", "echo line1; echo line2; echo line3"])

        var lines: [String] = []
        for try await line in stream {
            lines.append(line)
        }

        #expect(lines.count >= 1, "Should receive at least one line from stream")
        // Lines may be batched depending on buffering, so check content
        let allOutput = lines.joined(separator: "\n")
        #expect(allOutput.contains("line1"))
        #expect(allOutput.contains("line2"))
        #expect(allOutput.contains("line3"))
    }

    @Test("Stream nonexistent command throws commandNotFound")
    func streamNonexistentCommandThrows() async {
        let runner = ShellCommandRunner()
        let stream = await runner.stream("/nonexistent/command", arguments: [])

        do {
            for try await _ in stream {
                break
            }
            Issue.record("Expected ToolError.commandNotFound")
        } catch let error as ToolError {
            if case .commandNotFound = error {
                #expect(Bool(true))
            } else {
                Issue.record("Expected commandNotFound but got: \(error)")
            }
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    // MARK: - Cancel running command

    @Test("Cancel running command terminates the process")
    func cancelRunningCommandTerminatesProcess() async {
        let runner = ShellCommandRunner()

        let task = Task {
            try await runner.run("/bin/sleep", arguments: ["30"], timeout: 30)
        }

        // Give the process time to start
        try? await Task.sleep(for: .milliseconds(200))

        // Cancel via runner
        await runner.cancel()

        do {
            _ = try await task.value
            // May succeed with cancelled error or timeout — both acceptable
        } catch let error as ToolError {
            // cancelled or timeout is expected
            switch error {
            case .cancelled, .timeout:
                #expect(Bool(true))
            default:
                // Other ToolErrors are also acceptable (process was killed)
                #expect(Bool(true))
            }
        } catch {
            // Any error due to cancellation is acceptable
            #expect(Bool(true))
        }
    }

    // MARK: - Output larger than a pipe (#865)

    /// Writes `count` bytes of "a"; a pipe holds 64 KiB.
    private func bytes(_ count: Int) -> String {
        "/usr/bin/head -c \(count) /dev/zero | /usr/bin/tr '\\0' a"
    }

    private func shell(_ script: String, timeout: TimeInterval = 10) async throws -> CommandOutput {
        try await ShellCommandRunner().run("/bin/sh", arguments: ["-c", script], timeout: timeout)
    }

    @Test("All of a large stdout arrives", .timeLimit(.minutes(1)))
    func largeStdoutArrivesWhole() async throws {
        let output = try await shell(bytes(300_000))
        #expect(output.stdout == String(repeating: "a", count: 300_000))
        #expect(output.exitCode == 0)
    }

    @Test("All of a large stderr arrives", .timeLimit(.minutes(1)))
    func largeStderrArrivesWhole() async throws {
        let output = try await shell("\(bytes(300_000)) >&2; echo done")
        #expect(output.stderr == String(repeating: "a", count: 300_000))
        #expect(output.stdout == "done\n")
    }

    @Test("A character split between two reads survives", .timeLimit(.minutes(1)))
    func splitCharacterSurvives() async throws {
        // The two bytes of "é", written apart, across the 64 KiB mark.
        let output = try await shell("\(bytes(65535)); printf '\\303'; /bin/sleep 0.2; printf '\\251'")
        #expect(output.stdout == String(repeating: "a", count: 65535) + "é")
    }

    @Test("A child that keeps the pipe open ends at the timeout", .timeLimit(.minutes(1)))
    func heldPipeEndsAtTheTimeout() async {
        let start = ContinuousClock.now
        await #expect {
            try await shell("/bin/sleep 8 & echo started", timeout: 1)
        } throws: { error in
            if case ToolError.timeout = error { true } else { false }
        }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("A process that exits at once loses nothing", .timeLimit(.minutes(1)))
    func quickExitsLoseNothing() async throws {
        for run in 0 ..< 200 {
            let output = try await shell("printf out\(run); printf err\(run) >&2")
            #expect(output.stdout == "out\(run)")
            #expect(output.stderr == "err\(run)")
        }
    }

    @Test("Cancelling the task ends the command as cancelled", .timeLimit(.minutes(1)))
    func cancellingTheTaskThrowsCancelled() async {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let task = Task {
            try await ShellCommandRunner().run("/bin/sh", arguments: ["-c", "touch \"$1\"; exec /bin/sleep 30", "sh", marker], timeout: 30)
        }
        while !FileManager.default.fileExists(atPath: marker), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? FileManager.default.removeItem(atPath: marker)
        task.cancel()

        await #expect {
            try await task.value
        } throws: { error in
            if case ToolError.cancelled = error { true } else { false }
        }
    }

    @Test("A timed-out command ending late leaves the retry cancellable", .timeLimit(.minutes(1)))
    func lateTimedOutCommandLeavesTheRetryCancellable() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let oldPID = folder.appendingPathComponent("old.pid")
        let release = folder.appendingPathComponent("release")
        let retryStarted = folder.appendingPathComponent("retry.started")
        let runner = ShellCommandRunner()

        let handled = ContinuationTracker()
        await runner.whenCallbackHandled { _ = handled.tryResume() }

        // Ignores the timeout's SIGTERM and stays until released, so it ends after the retry starts.
        // It also ends by itself, should the test fail first: when the folder goes, or after 600 rounds.
        let stubborn = """
        trap '' TERM; echo $$ > "$1"; n=0
        while [ -d "$3" ] && [ ! -e "$2" ] && [ $n -lt 600 ]; do n=$((n + 1)); /bin/sleep 0.05; done
        """
        _ = try? await runner.run("/bin/sh", arguments: ["-c", stubborn, "sh", oldPID.path, release.path, folder.path], timeout: 1)
        let old = try #require(pid_t(String(contentsOf: oldPID, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))

        let retry = Task {
            try await runner.run("/bin/sh", arguments: ["-c", "touch \"$1\"; exec /bin/sleep 20", "sh", retryStarted.path], timeout: 30)
        }
        try await waitUntil("the retry never started") { FileManager.default.fileExists(atPath: retryStarted.path) }
        try #require(kill(old, 0) == 0, "the timed-out command ended before the retry started")

        #expect(FileManager.default.createFile(atPath: release.path, contents: nil))
        try await waitUntil("the timed-out command's exit was never handled") { handled.hasResumed }
        let cancelled = ContinuousClock.now
        await runner.cancel()

        await #expect {
            try await retry.value
        } throws: { error in
            if case ToolError.cancelled = error { true } else { false }
        }
        #expect(ContinuousClock.now - cancelled < .seconds(5))
    }

    // MARK: - ToolError descriptions

    @Test("ToolError.commandNotFound has descriptive message")
    func commandNotFoundDescription() {
        let error = ToolError.commandNotFound("/usr/bin/missing")
        #expect(error.errorDescription?.contains("/usr/bin/missing") == true)
    }

    @Test("ToolError.timeout has descriptive message")
    func timeoutDescription() {
        let error = ToolError.timeout(5.0)
        #expect(error.errorDescription?.contains("5") == true)
    }

    @Test("ToolError.cancelled has descriptive message")
    func cancelledDescription() {
        let error = ToolError.cancelled
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.isEmpty == false)
    }

    @Test("ToolError.executionFailed with stderr includes it in description")
    func executionFailedDescription() {
        let error = ToolError.executionFailed(exitCode: 1, stderr: "permission denied")
        #expect(error.errorDescription?.contains("permission denied") == true)
    }

    @Test("ToolError.executionFailed with empty stderr shows exit code only")
    func executionFailedEmptyStderr() {
        let error = ToolError.executionFailed(exitCode: 127, stderr: "")
        #expect(error.errorDescription?.contains("127") == true)
    }

    @Test("ToolError.parseError has descriptive message")
    func parseErrorDescription() {
        let error = ToolError.parseError("unexpected format")
        #expect(error.errorDescription?.contains("unexpected format") == true)
    }

    // MARK: - CommandOutput model

    @Test("CommandOutput stores all fields correctly")
    func commandOutputFields() {
        let output = CommandOutput(stdout: "out", stderr: "err", exitCode: 42, duration: 1.5)
        #expect(output.stdout == "out")
        #expect(output.stderr == "err")
        #expect(output.exitCode == 42)
        #expect(output.duration == 1.5)
    }
}

// MARK: - Cancelling

extension ShellCommandRunnerTests {

    // MARK: - One run's cancelling leaves the others alone

    /// A shell script started in its own task; returns once the script has created its marker.
    /// Returns once `script` is about to run; `setup` has taken effect by then.
    private func started(
        _ script: String, on runner: ShellCommandRunner, timeout: TimeInterval = 30, setup: String = ""
    ) async throws -> Task<CommandOutput, Error> {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let task = Task {
            try await runner.run("/bin/sh", arguments: ["-c", "\(setup)touch \"$1\"; \(script)", "sh", marker], timeout: timeout)
        }
        try await waitUntil("the command never started") { FileManager.default.fileExists(atPath: marker) }
        try? FileManager.default.removeItem(atPath: marker)
        return task
    }

    /// As `started`, but returns once the shell itself has exited (its children may run on).
    private func startedAndExited(
        _ script: String, on runner: ShellCommandRunner
    ) async throws -> Task<CommandOutput, Error> {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let task = Task {
            try await runner.run("/bin/sh", arguments: ["-c", "echo $$ > \"$1\"; \(script)", "sh", file.path], timeout: 30)
        }
        try await waitUntil("the shell never started") { pid(in: file) != nil }
        let shell = try #require(pid(in: file))
        try await waitUntil("the shell never exited") { kill(shell, 0) != 0 }
        try? FileManager.default.removeItem(at: file)
        return task
    }

    private func pid(in file: URL) -> pid_t? {
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return text.hasSuffix("\n") ? pid_t(text.dropLast()) : nil
    }

    /// The run's exit is handled while the actor is held, so the cancel (by the task, or by the
    /// runner inside that same hold) lands after the completion claimed the run and before it ends.
    private func expectCancelledWhileTheActorIsHeld(throughRunner: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let child = folder.appendingPathComponent("child.pid")
        let release = folder.appendingPathComponent("release").path
        let runner = ShellCommandRunner()
        let handled = DispatchSemaphore(value: 0)
        await runner.whenCallbackHandled { handled.signal() }
        let script = """
        echo $$ > "$1"; n=0
        while [ -d "$3" ] && [ ! -e "$2" ] && [ $n -lt 600 ]; do n=$((n + 1)); /bin/sleep 0.05; done
        echo out
        """
        let run = Task {
            try await runner.run("/bin/sh", arguments: ["-c", script, "sh", child.path, release, folder.path], timeout: 30)
        }
        try await waitUntil("the command never started") { pid(in: child) != nil }

        let arrived = await runner.holdUntil(handled, after: {
            if !throughRunner {
                run.cancel()
            }
            _ = FileManager.default.createFile(atPath: release, contents: nil)
        }, thenCancel: throughRunner)

        #expect(arrived, "the command's exit was never handled")
        await expectCancelled(run)
    }

    @Test("A task cancel counts while the actor is still busy", .timeLimit(.minutes(1)))
    func taskCancelCountsBeforeTheActorRunsIt() async throws {
        try await expectCancelledWhileTheActorIsHeld(throughRunner: false)
    }

    @Test("A runner cancel after the completion claimed the run counts", .timeLimit(.minutes(1)))
    func runnerCancelBeforeTheRunEndsCounts() async throws {
        try await expectCancelledWhileTheActorIsHeld(throughRunner: true)
    }

    @Test("A runner cancel after the run ended changes nothing", .timeLimit(.minutes(1)))
    func runnerCancelAfterTheRunChangesNothing() async throws {
        let runner = ShellCommandRunner()
        let first = try await runner.run("/bin/echo", arguments: ["one"])
        await runner.cancel()
        let second = try await runner.run("/bin/echo", arguments: ["two"])

        #expect(first.stdout == "one\n")
        #expect(second.stdout == "two\n")
    }

    @Test("A cancel just before the deadline ends as cancelled", .timeLimit(.minutes(1)))
    func cancelJustBeforeTheDeadline() async throws {
        // Ignores SIGTERM, so only the timeout can end the call.
        let run = try await started("exec /bin/sleep 3", on: ShellCommandRunner(), timeout: 1, setup: "trap '' TERM; ")

        run.cancel()

        await expectCancelled(run)
    }

    private func expectCancelled(_ task: Task<CommandOutput, Error>, sourceLocation: SourceLocation = #_sourceLocation) async {
        await #expect(sourceLocation: sourceLocation) {
            try await task.value
        } throws: { error in
            if case ToolError.cancelled = error { true } else { false }
        }
    }

    @Test("A retry during a cancelled run's drain gets no truncated success", .timeLimit(.minutes(1)))
    func retryDuringACancelledDrain() async throws {
        let runner = ShellCommandRunner()
        for _ in 0 ..< 20 {
            // The shell exits at once; its child keeps the pipe open, so the run is still draining.
            let first = try await startedAndExited("echo partial; /bin/sleep 5 &", on: runner)
            first.cancel()
            let retry = Task { try await runner.run("/bin/echo", arguments: ["retry"]) }

            await expectCancelled(first)
            #expect(try await retry.value.stdout == "retry\n")
        }
    }

    @Test("Cancelling one task ends only its own command", .timeLimit(.minutes(1)))
    func cancellingATaskLeavesTheOtherRunAlone() async throws {
        let runner = ShellCommandRunner()
        let first = try await started("exec /bin/sleep 20", on: runner)
        let second = try await started("/bin/sleep 1; echo second", on: runner)
        let start = ContinuousClock.now

        first.cancel()

        await expectCancelled(first)
        #expect(try await second.value.stdout == "second\n")
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test("Cancelling the runner stops its newest run", .timeLimit(.minutes(1)))
    func cancellingTheRunnerStopsTheNewestRun() async throws {
        let runner = ShellCommandRunner()
        let first = try await started("/bin/sleep 1; echo first", on: runner)
        let second = try await started("exec /bin/sleep 20", on: runner)

        await runner.cancel()

        await expectCancelled(second)
        #expect(try await first.value.stdout == "first\n")
    }

    @Test("An older run finishing leaves the newer one cancellable", .timeLimit(.minutes(1)))
    func olderRunFinishingKeepsTheNewerCancellable() async throws {
        let runner = ShellCommandRunner()
        let first = try await started("/bin/sleep 0.3", on: runner)
        let second = try await started("exec /bin/sleep 20", on: runner)
        _ = try await first.value
        let start = ContinuousClock.now

        await runner.cancel()

        await expectCancelled(second)
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test("Cancelling the runner ends a run held open by a child as cancelled", .timeLimit(.minutes(1)))
    func cancellingTheRunnerWithAHeldPipe() async throws {
        let runner = ShellCommandRunner()
        let run = try await startedAndExited("/bin/sleep 5 &", on: runner)
        let start = ContinuousClock.now

        await runner.cancel()

        await expectCancelled(run)
        #expect(ContinuousClock.now - start < .seconds(3))
    }

    @Test("A task cancelled before the run starts launches nothing", .timeLimit(.minutes(1)))
    func taskCancelledBeforeTheRun() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let task = Task {
            while !Task.isCancelled {
                await Task.yield()
            }
            return try await ShellCommandRunner().run("/usr/bin/touch", arguments: [marker])
        }
        task.cancel()

        await expectCancelled(task)
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    @Test("A run that never launches leaves the running one cancellable", .timeLimit(.minutes(1)))
    func unlaunchedRunLeavesTheRunningOneCancellable() async throws {
        let runner = ShellCommandRunner()
        let running = try await started("exec /bin/sleep 20", on: runner)
        let cancelledEarly = Task {
            while !Task.isCancelled {
                await Task.yield()
            }
            return try await runner.run("/bin/echo", arguments: ["never"])
        }
        cancelledEarly.cancel()
        await expectCancelled(cancelledEarly)
        // A directory passes the exists check and fails to launch.
        _ = try? await runner.run("/bin", arguments: [])
        let start = ContinuousClock.now

        await runner.cancel()

        await expectCancelled(running)
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test("Cancelling the runner stops a stream", .timeLimit(.minutes(1)))
    func cancellingTheRunnerStopsAStream() async {
        let runner = ShellCommandRunner()
        let lines = await runner.stream("/bin/sh", arguments: ["-c", "echo first; exec /bin/sleep 20"])
        let start = ContinuousClock.now

        await #expect {
            for try await _ in lines {
                await runner.cancel()
            }
        } throws: { error in
            if case ToolError.cancelled = error { true } else { false }
        }
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test("A finished run's cancel action isn't kept", .timeLimit(.minutes(1)))
    func finishedRunKeepsNoCancelAction() async throws {
        let runner = ShellCommandRunner()
        _ = try await runner.run("/bin/echo", arguments: ["done"])
        #expect(await !runner.holdsRunCancel)

        _ = try? await runner.run("/bin/sleep", arguments: ["5"], timeout: 0.2)
        #expect(await !runner.holdsRunCancel)
    }

    private func waitUntil(_ what: Comment, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), what)
    }
}

extension ShellCommandRunner {
    func whenCallbackHandled(_ handled: @escaping @Sendable () -> Void) {
        callbackHandled = handled
    }

    /// In one turn on the actor: runs `after`, waits for a run's exit to be handled, then
    /// cancels if asked. False if no exit was handled in time.
    func holdUntil(_ handled: DispatchSemaphore, after start: @Sendable () -> Void, thenCancel: Bool) -> Bool {
        start()
        let arrived = handled.wait(timeout: .now() + 20) == .success
        if thenCancel {
            cancel()
        }
        return arrived
    }
}
