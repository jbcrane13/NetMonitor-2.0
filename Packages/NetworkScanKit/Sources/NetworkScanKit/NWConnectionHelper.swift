import Foundation
import Network

/// Shared concurrent queue for NWConnection operations within the scan package.
public let scanQueue = DispatchQueue(label: "com.netmonitor.scan", qos: .userInitiated, attributes: .concurrent)

/// Outcome the classifier in ``withNWConnection(_:on:timeout:timeoutValue:classify:)``
/// returns for a given state transition.
public enum NWConnectionResolution<T: Sendable>: Sendable {
    /// Resolve and cancel the connection.
    case complete(T)
    /// Resolve and leave the connection running so the caller can keep using it
    /// (e.g. send/receive after `.ready`).
    case completeKeepAlive(T)
}

private actor NWConnectionOperationState<Value: Sendable> {
    private struct StoredValue: Sendable {
        let value: Value
    }

    private var continuation: CheckedContinuation<Value, Never>?
    private var pendingValue: StoredValue?
    private var isResolved = false
    private var timeoutTask: Task<Void, Never>?

    func install(_ continuation: CheckedContinuation<Value, Never>) {
        if isResolved, let pendingValue {
            continuation.resume(returning: pendingValue.value)
            self.pendingValue = nil
        } else {
            self.continuation = continuation
        }
    }

    func setTimeoutTask(_ task: Task<Void, Never>) {
        if isResolved {
            task.cancel()
        } else {
            timeoutTask = task
        }
    }

    /// Claims the one resolution. The winner cancels the connection, if it is to be
    /// cancelled, and only then calls ``deliver(_:)``: the caller must not be resumed
    /// while the connection has not been told to stop.
    func claim() -> Bool {
        guard !isResolved else { return false }
        isResolved = true
        timeoutTask?.cancel()
        timeoutTask = nil
        return true
    }

    /// Hands the claimed resolution's value to the caller.
    func deliver(_ value: Value) {
        if let continuation {
            continuation.resume(returning: value)
            self.continuation = nil
        } else {
            pendingValue = StoredValue(value: value)
        }
    }
}

/// Awaits the first relevant state transition on `connection` and returns the value
/// produced by `classify`, or `timeoutValue` after `timeout` elapses.
///
/// Wraps the recurring scan-phase pattern: start the connection on `queue`, race
/// state-handler callbacks against a timeout, and ensure exactly one resolution wins.
/// The classifier inspects each `NWConnection.State` and returns either a final
/// resolution or `nil` to keep waiting for further transitions.
///
/// On timeout and on `.complete(_)` `cancel()` has been called on the connection before
/// the helper returns. That starts the teardown; it does not wait for the connection to
/// report `.cancelled`, so the socket may close a moment after the helper returns.
/// `.completeKeepAlive(_)` skips cancellation so the caller can continue
/// using the live connection. The caller passes a freshly-constructed `NWConnection`
/// that has not yet been started.
///
/// `classify` is invoked synchronously on `queue` for every state transition
/// (the same queue `connection` is started on), so callers that need to measure
/// elapsed time can capture a start timestamp before calling this function and
/// read it inside `classify` without an actor hop.
public func withNWConnection<T: Sendable>(
    _ connection: NWConnection,
    on queue: DispatchQueue = scanQueue,
    timeout: Duration,
    timeoutValue: T,
    classify: @escaping @Sendable (NWConnection.State) -> NWConnectionResolution<T>?
) async -> T {
    await withConnectionOperation(
        start: { handler in
            connection.stateUpdateHandler = handler
            connection.start(queue: queue)
        },
        cancel: { connection.cancel() },
        timeout: timeout,
        timeoutValue: timeoutValue,
        classify: classify
    )
}

/// The race behind ``withNWConnection(_:on:timeout:timeoutValue:classify:)``, with the
/// connection's two actions passed in so a test can stand in for them: `start` installs the
/// state handler and starts the connection, `cancel` cancels it.
func withConnectionOperation<T: Sendable>(
    start: (@escaping @Sendable (NWConnection.State) -> Void) -> Void,
    cancel: @escaping @Sendable () -> Void,
    timeout: Duration,
    timeoutValue: T,
    classify: @escaping @Sendable (NWConnection.State) -> NWConnectionResolution<T>?
) async -> T {
    let operationState = NWConnectionOperationState<T>()

    return await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            Task {
                await operationState.install(continuation)
                let timeoutTask = Task {
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    if await operationState.claim() {
                        cancel()
                        await operationState.deliver(timeoutValue)
                    }
                }
                await operationState.setTimeoutTask(timeoutTask)
            }

            start { state in
                guard let resolution = classify(state) else { return }
                Task {
                    switch resolution {
                    case .complete(let value):
                        guard await operationState.claim() else { return }
                        cancel()
                        await operationState.deliver(value)
                    case .completeKeepAlive(let value):
                        guard await operationState.claim() else { return }
                        await operationState.deliver(value)
                    }
                }
            }
        }
    } onCancel: {
        cancel()
        Task {
            if await operationState.claim() {
                await operationState.deliver(timeoutValue)
            }
        }
    }
}
