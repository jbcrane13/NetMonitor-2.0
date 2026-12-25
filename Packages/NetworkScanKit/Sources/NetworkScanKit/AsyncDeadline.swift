import Foundation

/// Bounds how long a caller waits even if an operation cannot honor cancellation.
/// An operation can outlive this call. Give it only state it can safely continue to use.
public enum AsyncDeadline {
    public static func run<Value: Sendable>(
        for duration: Duration,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value? {
        await run(
            until: ContinuousClock.now + duration,
            now: { ContinuousClock.now },
            sleep: { try await ContinuousClock().sleep(until: $0) },
            operation: operation
        )
    }

    /// Shares one deadline across work that starts at different times.
    static func run<Value: Sendable>(
        until deadline: ContinuousClock.Instant,
        now: @escaping @Sendable () -> ContinuousClock.Instant,
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value? {
        guard !Task.isCancelled, now() < deadline else { return nil }
        let (results, result) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let worker = Task {
            defer { result.finish() }
            guard !Task.isCancelled, now() < deadline else { return }
            let value = await operation()
            if now() < deadline {
                result.yield(value)
            }
        }
        let timer = Task {
            do {
                try await sleep(deadline)
                result.finish()
            } catch {
                // The operation already completed or the caller cancelled.
            }
        }
        defer {
            worker.cancel()
            timer.cancel()
        }

        var iterator = results.makeAsyncIterator()
        let value = await iterator.next()
        return Task.isCancelled ? nil : value
    }
}
