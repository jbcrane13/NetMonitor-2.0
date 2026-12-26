import Testing
import NetMonitorCore
import Synchronization
@testable import NetMonitor_macOS

@Suite("Pro detail Bonjour resolution")
struct BonjourDetailLookupTests {
    @Test func onlyTheFirstEightyServicesResolveWithAtMostEightLookups() async {
        let counts = Mutex((started: 0, active: 0, peak: 0))
        let lookup = BonjourDetailLookup(ipv4Addresses: { _ in
            counts.withLock {
                $0.started += 1
                $0.active += 1
                $0.peak = max($0.peak, $0.active)
            }
            try? await Task.sleep(for: .milliseconds(10))
            counts.withLock { $0.active -= 1 }
            return ["192.0.2.10"]
        })
        let stream = AsyncStream { continuation in
            for index in 0 ..< 100 {
                continuation.yield(BonjourService(name: "Service \(index)", type: "_http._tcp"))
            }
            continuation.finish()
        }

        let began = ContinuousClock.now
        let labels = await lookup.labels(in: stream, for: "192.0.2.10")
        let elapsed = ContinuousClock.now - began
        let actual = counts.withLock { $0 }
        print("80-service Bonjour fixture completed in \(elapsed), peak \(actual.peak)")
        #expect(actual.started == 80)
        #expect(actual.peak > 1)
        #expect(actual.peak <= 8)
        #expect(actual.active == 0)
        #expect(labels == Set((0 ..< 80).map { "Service \($0) (_http._tcp)" }))
    }

    @Test func cancellingALookupCancelsItsResolver() async throws {
        let started = Mutex(false)
        let cancelled = Mutex(false)
        let lookup = BonjourDetailLookup(ipv4Addresses: { _ in
            started.withLock { $0 = true }
            do {
                try await Task.sleep(for: .seconds(10))
            } catch {
                cancelled.withLock { $0 = true }
            }
            return ["192.0.2.10"]
        })
        let stream = AsyncStream { continuation in
            continuation.yield(BonjourService(name: "Held", type: "_http._tcp"))
            continuation.finish()
        }

        let task = Task { await lookup.labels(in: stream, for: "192.0.2.10") }
        defer { task.cancel() }
        try #require(await poll { started.withLock { $0 } })
        task.cancel()
        #expect(await task.value.isEmpty)
        #expect(await poll { cancelled.withLock { $0 } })
    }
}
