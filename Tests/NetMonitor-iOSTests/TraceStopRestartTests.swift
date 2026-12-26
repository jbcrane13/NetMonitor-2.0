import Foundation
import NetMonitorCore
import Synchronization
import Testing
@testable import NetMonitor_iOS

/// A trace service whose streams the test drives by hand. The first trace can be held
/// before it hands back its stream, as a slow start would be.
@MainActor
final class HeldTracerouteService: TracerouteServiceProtocol {
    private(set) var hosts: [String] = []
    private(set) var streams: [AsyncStream<TracerouteHop>.Continuation] = []
    nonisolated let ended = Mutex<Set<Int>>([])
    var holdsFirst = false
    private var gate: CheckedContinuation<Void, Never>?

    func trace(host: String, maxHops: Int?, timeout: TimeInterval?) async -> AsyncStream<TracerouteHop> {
        let index = hosts.count
        hosts.append(host)
        let (stream, continuation) = AsyncStream.makeStream(of: TracerouteHop.self)
        continuation.onTermination = { _ in _ = self.ended.withLock { $0.insert(index) } }
        streams.append(continuation)
        if holdsFirst, index == 0 {
            await withCheckedContinuation { gate = $0 }
        }
        return stream
    }

    func release() {
        gate?.resume()
        gate = nil
    }

    /// Lets a held trace return and ends every stream, also when a test leaves early.
    func tearDown() {
        release()
        streams.forEach { $0.finish() }
    }

    /// The real service stops every trace under way.
    func stop() async {
        streams.forEach { $0.finish() }
    }

    func isOver(_ index: Int) -> Bool {
        ended.withLock { $0.contains(index) }
    }
}

private final class NoPlaces: GeoLocationServiceProtocol {
    func lookup(ip: String) async throws -> GeoLocation {
        throw GeoLocationError.lookupFailed("none")
    }
}

private func hop(_ number: Int) -> TracerouteHop {
    TracerouteHop(hopNumber: number, ipAddress: nil, isTimeout: true)
}

/// Waits for the service to have been asked for `count` traces, and stops here if it wasn't.
@MainActor
private func require(_ count: Int, tracesOn service: HeldTracerouteService) async throws {
    await waitUntil { service.streams.count >= count }
    try #require(service.streams.count >= count)
}

@Suite(.serialized)
@MainActor
struct TracerouteStopRestartTests {
    let service = HeldTracerouteService()
    let log = ToolActivityLog()

    private func makeVM() -> TracerouteToolViewModel {
        let vm = TracerouteToolViewModel(tracerouteService: service, activityLog: log)
        vm.host = "first.example"
        return vm
    }

    @Test func aStoppedTraceLeavesTheNextOneRunning() async throws {
        service.holdsFirst = true
        defer { service.tearDown() }
        let vm = makeVM()
        vm.startTrace()
        try await require(1, tracesOn: service)
        service.streams[0].yield(hop(9))
        vm.stopTrace()
        vm.host = "second.example"
        vm.startTrace()
        try await require(2, tracesOn: service)
        service.release()
        await waitUntil { service.isOver(0) }
        service.streams[1].yield(hop(1))
        await waitUntil { vm.hops.count == 1 }

        #expect(vm.isRunning)
        #expect(vm.hops.map(\.hopNumber) == [1])
        #expect(service.isOver(0))
        #expect(!service.isOver(1))
        #expect(log.entries.map(\.target) == ["first.example"])

        service.streams[1].finish()
        await waitUntil { !vm.isRunning }
        #expect(!vm.isRunning)
        #expect(vm.hops.map(\.hopNumber) == [1])
        #expect(log.entries.map(\.target) == ["second.example", "first.example"])
        #expect(log.entries.first?.result == "1 hops")
    }

    @Test func aStopAfterTwoHopsLogsThatTraceOnce() async throws {
        defer { service.tearDown() }
        let vm = makeVM()
        vm.startTrace()
        try await require(1, tracesOn: service)
        service.streams[0].yield(hop(1))
        service.streams[0].yield(hop(2))
        await waitUntil { vm.hops.count == 2 }
        vm.host = "typed-next.example"
        vm.stopTrace()
        vm.stopTrace()
        await waitUntil { service.isOver(0) }
        #expect(service.isOver(0))
        // A second trace's hop arrives after whatever the stopped one's task still had to do.
        vm.startTrace()
        try await require(2, tracesOn: service)
        service.streams[1].yield(hop(1))
        await waitUntil { vm.hops.count == 1 }

        #expect(log.entries.map(\.target) == ["first.example"])
        #expect(log.entries.first?.result == "2 hops")
    }

    @Test func aTraceStoppedBeforeItStartsSendsNothing() async throws {
        defer { service.tearDown() }
        let vm = makeVM()
        vm.startTrace()
        vm.stopTrace()
        vm.host = "second.example"
        vm.startTrace()
        try await require(1, tracesOn: service)
        service.streams[0].yield(hop(1))
        await waitUntil { vm.hops.count == 1 }

        #expect(service.hosts == ["second.example"])
    }

    @Test func aHostEditedBeforeTheTraceRunsIsNotProbed() async throws {
        defer { service.tearDown() }
        let vm = makeVM()
        vm.startTrace()
        vm.host = "typed-next.example"
        try await require(1, tracesOn: service)

        #expect(service.hosts == ["first.example"])
    }

    @Test func aFinishedTraceLogsTheHostItStartedWith() async throws {
        defer { service.tearDown() }
        let vm = makeVM()
        vm.startTrace()
        try await require(1, tracesOn: service)
        vm.host = "typed-next.example"
        service.streams[0].yield(hop(1))
        service.streams[0].finish()
        await waitUntil { !vm.isRunning }

        #expect(log.entries.map(\.target) == ["first.example"])
    }
}

@Suite(.serialized)
@MainActor
struct GeoTraceStopRestartTests {
    let service = HeldTracerouteService()
    let log = ToolActivityLog()

    private func makeVM() -> GeoTraceViewModel {
        let vm = GeoTraceViewModel(tracerouteService: service, geoLocationService: NoPlaces(), activityLog: log)
        vm.host = "first.example"
        return vm
    }

    @Test func aStoppedTraceLeavesTheNextOneRunning() async throws {
        service.holdsFirst = true
        defer { service.tearDown() }
        let vm = makeVM()
        vm.startTrace()
        try await require(1, tracesOn: service)
        service.streams[0].yield(hop(9))
        vm.stopTrace()
        vm.host = "second.example"
        vm.startTrace()
        try await require(2, tracesOn: service)
        service.release()
        await waitUntil { service.isOver(0) }
        service.streams[1].yield(hop(1))
        await waitUntil { vm.hops.count == 1 }

        #expect(vm.isRunning)
        #expect(vm.hops.map(\.hop.hopNumber) == [1])
        #expect(service.isOver(0))
        #expect(!service.isOver(1))
        #expect(log.entries.map(\.target) == ["first.example"])

        service.streams[1].finish()
        await waitUntil { !vm.isRunning }
        #expect(!vm.isRunning)
        #expect(vm.hops.map(\.hop.hopNumber) == [1])
        #expect(log.entries.map(\.target) == ["second.example", "first.example"])
        #expect(log.entries.first?.result == "1 hops")
    }

    @Test func aStopAfterTwoHopsLogsThatTraceOnce() async throws {
        defer { service.tearDown() }
        let vm = makeVM()
        vm.startTrace()
        try await require(1, tracesOn: service)
        service.streams[0].yield(hop(1))
        service.streams[0].yield(hop(2))
        await waitUntil { vm.hops.count == 2 }
        vm.host = "typed-next.example"
        vm.stopTrace()
        vm.stopTrace()
        await waitUntil { service.isOver(0) }
        #expect(service.isOver(0))
        // A second trace's hop arrives after whatever the stopped one's task still had to do.
        vm.startTrace()
        try await require(2, tracesOn: service)
        service.streams[1].yield(hop(1))
        await waitUntil { vm.hops.count == 1 }

        #expect(log.entries.map(\.target) == ["first.example"])
        #expect(log.entries.first?.result == "2 hops")
    }

    @Test func aTraceStoppedBeforeItStartsSendsNothing() async throws {
        defer { service.tearDown() }
        let vm = makeVM()
        vm.startTrace()
        vm.stopTrace()
        vm.host = "second.example"
        vm.startTrace()
        try await require(1, tracesOn: service)
        service.streams[0].yield(hop(1))
        await waitUntil { vm.hops.count == 1 }

        #expect(service.hosts == ["second.example"])
    }

    @Test func aHostEditedBeforeTheTraceRunsIsNotProbed() async throws {
        defer { service.tearDown() }
        let vm = makeVM()
        vm.startTrace()
        vm.host = "typed-next.example"
        try await require(1, tracesOn: service)

        #expect(service.hosts == ["first.example"])
    }
}
