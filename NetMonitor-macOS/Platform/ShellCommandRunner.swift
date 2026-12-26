//
//  ShellCommandRunner.swift
//  NetMonitor
//
//  Reusable actor for executing shell commands with streaming and timeout support.
//

import Foundation

/// Error types for shell command execution
enum ToolError: Error, LocalizedError {
    case commandNotFound(String)
    case timeout(TimeInterval)
    case cancelled
    case executionFailed(exitCode: Int32, stderr: String)
    case parseError(String)

    var errorDescription: String? {
        switch self {
        case .commandNotFound(let path):
            return "Command not found: \(path)"
        case .timeout(let duration):
            return "Command timed out after \(Int(duration)) seconds"
        case .cancelled:
            return "Command was cancelled"
        case .executionFailed(let exitCode, let stderr):
            if stderr.isEmpty {
                return "Command failed with exit code \(exitCode)"
            }
            return "Command failed (exit \(exitCode)): \(stderr)"
        case .parseError(let message):
            return "Parse error: \(message)"
        }
    }
}

/// Result of a completed shell command
struct CommandOutput {
    let stdout: String
    let stderr: String
    let exitCode: Int32
    let duration: TimeInterval
}

/// Runs a command to its end. Services take this so tests can stand in for the real commands (#824).
protocol CommandRunning: Sendable {
    func run(_ executable: String, arguments: [String], timeout: TimeInterval) async throws -> CommandOutput
}

extension ShellCommandRunner: CommandRunning {}

/// Actor for executing shell commands safely
actor ShellCommandRunner {
    private var currentProcess: Process?
    private var isCancelled = false
    /// For tests: a launched `run` handled its command's exit. A run already over calls it last.
    var callbackHandled: (@Sendable () -> Void)?
    /// Cancels the newest `run`, until it finishes; `flag` tells the runs apart.
    private var currentRun: (flag: ContinuationTracker, cancel: @Sendable () -> Void)?
    var holdsRunCancel: Bool { currentRun != nil }

    /// Run a command and return the full output
    /// - Parameters:
    ///   - executable: Path to the executable (e.g., "/sbin/ping")
    ///   - arguments: Command arguments
    ///   - timeout: Maximum execution time in seconds (default 30)
    /// - Returns: CommandOutput with stdout, stderr, exit code, and duration
    func run(
        _ executable: String,
        arguments: [String],
        timeout: TimeInterval = 30
    ) async throws -> CommandOutput {
        // Verify executable exists
        guard FileManager.default.fileExists(atPath: executable) else {
            throw ToolError.commandNotFound(executable)
        }

        isCancelled = false
        let startTime = Date()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // Read both pipes while the process runs: it blocks once one holds 64 KiB (#865).
        let output = PipeReader(stdoutPipe), errors = PipeReader(stderrPipe)

        // This run's own outcome and cancelling: another run on this runner can't touch them.
        let tracker = ContinuationTracker(), cancelled = ContinuationTracker()
        let cancelRun: @Sendable () -> Void = {
            // Flag first: output cut off by stop() must never read as a result, and a
            // completion that claimed the run but hasn't read the flag yet must see it.
            _ = cancelled.tryResume()
            guard !tracker.hasResumed else { return }
            if process.isRunning {
                process.terminate()
            }
            output.stop()
            errors.stop()
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Set up timeout
                let timeoutTask = Task {
                    try await Task.sleep(for: .seconds(timeout))
                    if tracker.tryResume() {
                        process.terminate()
                        output.stop()
                        errors.stop()
                        let wasCancelled = await self.finish(cancelled)
                        continuation.resume(throwing: wasCancelled ? ToolError.cancelled : .timeout(timeout))
                    }
                }

                // Use terminationHandler (OS-called on a GCD thread) instead of
                // Task.detached { waitUntilExit() } — the latter blocks a cooperative
                // thread and causes timeouts under heavy parallel test load.
                process.terminationHandler = { [weak self, callbackHandled] proc in
                    let duration = Date().timeIntervalSince(startTime)

                    Task {
                        // The timeout runs until both pipes end: a child can hold one open.
                        let stdout = await output.text()
                        let stderr = await errors.text()
                        timeoutTask.cancel()

                        if tracker.tryResume() {
                            callbackHandled?()
                            if await self?.finish(cancelled) ?? cancelled.hasResumed {
                                continuation.resume(throwing: ToolError.cancelled)
                            } else {
                                continuation.resume(returning: CommandOutput(
                                    stdout: stdout,
                                    stderr: stderr,
                                    exitCode: proc.terminationStatus,
                                    duration: duration
                                ))
                            }
                        } else {
                            callbackHandled?()
                        }
                    }
                }

                // Run process
                do {
                    if Task.isCancelled {
                        throw ToolError.cancelled
                    }
                    try process.run()
                    // Only a launched run becomes the newest, so a failed or cancelled one
                    // can't take the running one's place. No await since the launch.
                    currentProcess = nil
                    currentRun = (cancelled, cancelRun)
                } catch {
                    timeoutTask.cancel()
                    output.stop()
                    errors.stop()
                    if tracker.tryResume() {
                        let failure = ToolError.executionFailed(exitCode: -1, stderr: error.localizedDescription)
                        continuation.resume(throwing: error as? ToolError ?? failure)
                    }
                    return
                }
            }
        } onCancel: {
            _ = cancelled.tryResume()
            // Ending the command goes through the actor, so it can't land mid-launch.
            Task { await self.perform(cancelRun) }
        }
    }

    /// Stream command output line-by-line
    /// - Parameters:
    ///   - executable: Path to the executable
    ///   - arguments: Command arguments
    /// - Returns: AsyncThrowingStream of output lines
    func stream(
        _ executable: String,
        arguments: [String]
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task {
                // Verify executable exists
                guard FileManager.default.fileExists(atPath: executable) else {
                    continuation.finish(throwing: ToolError.commandNotFound(executable))
                    return
                }

                self.resetCancelled()

                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                self.setCurrentProcess(process)

                // One reader yields whole lines in order until end of file, then the exit
                // status decides how the stream ends. Reading in the termination handler lost
                // output written just before exit and could reorder lines (#474).
                let (exits, exitContinuation) = AsyncStream<Int32>.makeStream()
                process.terminationHandler = { proc in
                    exitContinuation.yield(proc.terminationStatus)
                    exitContinuation.finish()
                }

                do {
                    try process.run()
                } catch {
                    self.clearCurrentProcess()
                    continuation.finish(throwing: ToolError.executionFailed(exitCode: -1, stderr: error.localizedDescription))
                    return
                }

                do {
                    for try await line in stdoutPipe.fileHandleForReading.bytes.lines where !line.isEmpty {
                        continuation.yield(line)
                    }
                } catch {
                    // A read error ends the output; the exit status still decides the result.
                }
                var status: Int32 = -1
                for await exitStatus in exits {
                    status = exitStatus
                }

                self.clearCurrentProcess()
                if self.isCancelled {
                    continuation.finish(throwing: ToolError.cancelled)
                } else if status != 0 {
                    let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    continuation.finish(throwing: ToolError.executionFailed(exitCode: status, stderr: stderr))
                } else {
                    continuation.finish()
                }
            }
        }
    }

    /// Cancel the currently running command
    func cancel() {
        isCancelled = true
        currentProcess?.terminate()
        currentProcess = nil
        currentRun?.cancel()
        currentRun = nil
    }

    private func perform(_ action: @Sendable () -> Void) {
        action()
    }

    /// Ends a run: drops its cancel action and says whether it was cancelled, in one
    /// step, so `cancel()` either counts for the run or finds it over.
    private func finish(_ flag: ContinuationTracker) -> Bool {
        if currentRun?.flag === flag {
            currentRun = nil
        }
        return flag.hasResumed
    }

    private func setCurrentProcess(_ process: Process) {
        currentProcess = process
        currentRun = nil
    }

    private func clearCurrentProcess() {
        currentProcess = nil
    }

    private func resetCancelled() {
        isCancelled = false
    }
}

// MARK: - PipeReader

/// Collects what a pipe delivers, as it arrives, until its end or `stop()`. No thread waits.
private struct PipeReader: Sendable {
    private let handle: FileHandle
    private let chunks: AsyncStream<Data>.Continuation
    private let collected: Task<Data, Never>

    init(_ pipe: Pipe) {
        let (stream, chunks) = AsyncStream<Data>.makeStream()
        handle = pipe.fileHandleForReading
        handle.readabilityHandler = { handle in
            let data = handle.availableData
            guard data.isEmpty else {
                chunks.yield(data)
                return
            }
            handle.readabilityHandler = nil
            chunks.finish()
        }
        self.chunks = chunks
        collected = Task { await stream.reduce(into: Data()) { $0.append($1) } }
    }

    func stop() {
        handle.readabilityHandler = nil
        chunks.finish()
    }

    /// Decoded only when complete, so a character split across two reads survives.
    func text() async -> String {
        await String(data: collected.value, encoding: .utf8) ?? ""
    }
}
