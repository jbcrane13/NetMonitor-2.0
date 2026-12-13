import Foundation
import NetworkScanKit
import Testing
@testable import NetMonitorCore

/// #718: one scan at a time. A scan is reserved when it is asked for, not when its task gets as far
/// as the engine, so a second request made in between is ignored instead of running a second
/// pipeline against the same engine.
@Suite("Discovery runs one scan at a time", .serialized)
@MainActor
struct DiscoveryScanReservationTests {
    /// Stays shut until the test opens it, whatever happens to the waiting task: a phase that
    /// doesn't notice cancellation at once.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?

        func wait() async {
            await withCheckedContinuation { continuation in
                let open = lock.withLock {
                    if !isOpen { waiter = continuation }
                    return isOpen
                }
                if open { continuation.resume() }
            }
        }

        func finish() {
            let waiting = lock.withLock {
                isOpen = true
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume()
        }
    }

    /// Holds the scan open until the test lets it go.
    private struct GatedPhase: ScanPhase, Sendable {
        let id: ScanPhaseID = "reservationFixture"
        let displayName = "Fixture"
        let weight: Double = 1.0
        let gate: Gate

        func execute(context: ScanContext, accumulator: ScanAccumulator, onProgress: @Sendable (Double) async -> Void) async {
            await gate.wait()
            await onProgress(1)
        }
    }

    private final class Scans {
        var started = 0
        var gates: [Gate] = []
    }

    private func makeService(_ scans: Scans) throws -> DeviceDiscoveryService {
        let clock = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        let defaults = try #require(UserDefaults(suiteName: "discovery-reservation-\(UUID().uuidString)"))
        return DeviceDiscoveryService(userDefaults: defaults, joinClock: clock) { _, _ in
            scans.started += 1
            let gate = Gate()
            scans.gates.append(gate)
            return ScanPipeline(steps: [ScanPipeline.Step(phases: [GatedPhase(gate: gate)], concurrent: false)])
        }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test func twoRequestsAtOnceStartOnePipeline() async throws {
        let scans = Scans()
        let service = try makeService(scans)

        // Both are asked for before either scan's task has run.
        let first = Task { await service.scanNetwork(subnet: "192.0.2") }
        let second = Task { await service.scanNetwork(profile: nil) }
        await waitUntil { scans.started > 0 }
        await second.value
        #expect(scans.started == 1)
        #expect(service.isScanning)

        scans.gates.forEach { $0.finish() }
        await first.value
        #expect(scans.started == 1)
        #expect(!service.isScanning)
    }

    @Test func aScanIsReservedAsSoonAsItIsAskedFor() async throws {
        let scans = Scans()
        let service = try makeService(scans)

        async let scan: Void = service.scanNetwork(subnet: "192.0.2")
        await Task.yield()
        // Asked for, though its task may not have reached the engine yet.
        #expect(service.isScanning || scans.started == 1)
        await waitUntil { scans.started == 1 }
        scans.gates.forEach { $0.finish() }
        await scan
        #expect(!service.isScanning)
    }

    @Test func aStoppedScanWindingDownDoesNotEndTheNextOne() async throws {
        let scans = Scans()
        let service = try makeService(scans)

        let stopped = Task { await service.scanNetwork(subnet: "192.0.2") }
        await waitUntil { scans.started == 1 }
        service.stopScan()
        #expect(!service.isScanning)

        let next = Task { await service.scanNetwork(subnet: "192.0.2") }
        await waitUntil { scans.started == 2 }
        // The stopped scan ends while the next one runs.
        scans.gates[0].finish()
        await stopped.value
        #expect(service.isScanning, "the stopped scan's end is not the running scan's")

        scans.gates[1].finish()
        await next.value
        #expect(!service.isScanning)
    }
}
