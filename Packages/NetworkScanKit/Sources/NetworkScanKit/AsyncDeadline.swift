import Foundation

/// Bounds how long a caller waits even if an operation cannot honor cancellation.
/// An operation can outlive this call. Give it only state it can safely continue to use.
public enum AsyncDeadline {
    public static func run<Value: Sendable>(
        for duration: Duration,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value? {
        guard !Task.isCancelled else { return nil }
        let deadline = ContinuousClock.now + duration
        let (results, result) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let worker = Task {
            defer { result.finish() }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
            let value = await operation()
            if ContinuousClock.now < deadline {
                result.yield(value)
            }
        }
        let timer = Task {
            do {
                try await ContinuousClock().sleep(until: deadline)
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
