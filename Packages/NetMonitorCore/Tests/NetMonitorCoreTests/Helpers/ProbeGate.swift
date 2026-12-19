import Foundation

/// Holds a mocked probe in flight until the test opens it. The probe runs on a URL-loading
/// thread, so it blocks there, bounded by `timeout` so a failed test can't hang the runner.
/// Once open, every later probe passes straight through.
final class ProbeGate: @unchecked Sendable {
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

    /// Waits at most `timeout` for a probe to enter, and returns whether one has.
    @discardableResult
    func waitForEntry(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !hasEntered, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return hasEntered
    }
}
