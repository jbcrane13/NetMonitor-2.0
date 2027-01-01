import Foundation
import NetMonitorCore
import Synchronization
import SwiftUI
import Testing
@testable import NetMonitor_iOS

/// A trace service whose streams the test drives by hand. The first trace can be held
/// before it hands back its stream, as a slow start would be.
@MainActor
final class HeldTracerouteService: TracerouteServiceProtocol {
    private(set) var hosts: [String] = []
    private(set) var streams: [AsyncStream<TraceEvent>.Continuation] = []
    nonisolated let ended = Mutex<Set<Int>>([])
    var holdsFirst = false
    private var gate: CheckedContinuation<Void, Never>?

    func trace(host: String, maxHops: Int?, timeout: TimeInterval?) async -> AsyncStream<TraceEvent> {
        let index = hosts.count
        hosts.append(host)
        let (stream, continuation) = AsyncStream.makeStream(of: TraceEvent.self)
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

    /// The hosts another server was asked about, and whether each request had been ended when its answer came.
    private(set) var asked: [String] = []
    private(set) var wasEnded: [Bool] = []
    private var answers: [CheckedContinuation<RemoteTrace, Never>] = []

    /// Answers when the test says so, also once it was cancelled: no answer can come later.
    func traceRemotely(host: String, maxHops: Int) async -> RemoteTrace {
        asked.append(host)
        let answer = await withCheckedContinuation { answers.append($0) }
        wasEnded.append(Task.isCancelled)
        return answer
    }

    func answer(_ answer: RemoteTrace) {
        // `removeFirst` on an empty list crashes the test app and ends the whole run (#1267).
        guard !answers.isEmpty else {
            Issue.record("Nothing was asked, so there is nothing to answer")
            return
        }
        answers.removeFirst().resume(returning: answer)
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

private func hop(_ number: Int) -> TraceEvent {
    .hop(TracerouteHop(hopNumber: number, hostname: "router.example"))
}

/// Waits for the service to have been asked for `count` traces, and stops here if it wasn't.
@MainActor
private func require(_ count: Int, tracesOn service: HeldTracerouteService) async throws {
    await waitUntil({ service.streams.count >= count }, timeout: stallTolerance)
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
        #expect(log.entries.first?.result == "1 hop")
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

/// "Trace from another server", with the page on screen (#811).
@Suite(.serialized)
@MainActor
struct TracerouteAskTests {
    let service = HeldTracerouteService()
    let log = ToolActivityLog()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 900))
    static let route = RemoteTrace.route([TracerouteHop(hopNumber: 1, ipAddress: "203.0.113.9", times: [31])], place: "Vienna, Austria")

    /// A trace as long as the hop limit that found no route, the tap, and then another host typed.
    private func ask() async throws -> TracerouteToolViewModel {
        let vm = TracerouteToolViewModel(tracerouteService: service, activityLog: log)
        window.rootViewController = UIHostingController(rootView: TracerouteToolView(viewModel: vm))
        window.isHidden = false
        vm.host = "first.example"
        vm.startTrace()
        try await require(1, tracesOn: service)
        for number in 1 ... vm.maxHops { service.streams[0].yield(hop(number)) }
        service.streams[0].yield(.routeUnknown(responseTime: 4, canAskRemote: true))
        service.streams[0].finish()
        // A slow runner needs more than the default 2 s, and nothing below means anything without these (#1267).
        await waitUntil({ !vm.isRunning }, timeout: stallTolerance)
        try #require(vm.report.offer != nil)
        #expect(vm.insightRequest == nil)
        #expect(service.asked.isEmpty)

        vm.askRemote()
        vm.askRemote()
        await waitUntil({ !service.asked.isEmpty }, timeout: stallTolerance)
        try #require(!service.asked.isEmpty)
        vm.host = "second.example"
        return vm
    }

    @Test func theAnswerIsShownAsAnotherServersRoute() async throws {
        let vm = try await ask()
        service.answer(Self.route)
        await waitUntil({ !vm.report.isAsking }, timeout: stallTolerance)

        #expect(service.asked == ["first.example"])
        #expect(vm.report.rows.map(\.ipAddress) == ["203.0.113.9"])
        #expect(vm.insightRequest?.observations.first == "Traced by check-host.net from Vienna, Austria, not from this device.")
        #expect(log.entries.map(\.result) == ["1 hop from Vienna, Austria", "Route unknown"])
    }

    /// A green badge says that the target itself answered. The times are slow, so nothing else on the page is green.
    @Test(arguments: ["target", "router", "silent"])
    func onlyTheTargetIsGreen(end: String) async throws {
        window.windowScene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        defer { window.isHidden = true }
        let vm = try await ask()
        let last = TracerouteHop(hopNumber: 2, ipAddress: "203.0.113.10", times: end == "silent" ? [] : [400], isTimeout: end == "silent")
        let route = [TracerouteHop(hopNumber: 1, ipAddress: "203.0.113.9", times: [400]), last]
        service.answer(.route(route, place: nil, end: end == "target" ? .target : .hopLimit(2)))
        await waitUntil({ !vm.report.isAsking }, timeout: stallTolerance)

        let picture = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try Attachment.record(Array(#require(picture.pngData())), named: "1170-end-\(end).png")
        let context = try #require(CGContext(data: nil, width: 400, height: 900, bitsPerComponent: 8, bytesPerRow: 1600,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        try context.draw(#require(picture.cgImage), in: CGRect(x: 0, y: 0, width: 400, height: 900))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let colors = (0 ..< 360_000).map { (red: Int(bytes[$0 * 4]), green: Int(bytes[$0 * 4 + 1]), blue: Int(bytes[$0 * 4 + 2])) }
        #expect(colors.contains { $0.red > $0.green + 60 && $0.red > $0.blue + 60 }, "The rows should be on screen, with their times in red")
        #expect(colors.contains { $0.green > $0.blue + 15 && $0.green > $0.red + 30 } == (end == "target"))
    }

    @Test(arguments: ["stop", "new trace", "clear", "leave"])
    func aRequestTheUserEndedShowsNothing(ending: String) async throws {
        let vm = try await ask()
        switch ending {
        case "stop": vm.stopTrace()
        case "new trace": vm.startTrace()
        case "clear": vm.clearResults()
        default: window.rootViewController = UIViewController()
        }
        await waitUntil({ !vm.report.isAsking }, timeout: stallTolerance)
        service.answer(Self.route)
        await waitUntil({ !service.wasEnded.isEmpty }, timeout: stallTolerance)

        #expect(service.wasEnded == [true])
        #expect(vm.hops.isEmpty)
        #expect(vm.report.host == ["new trace": "second.example", "clear": ""][ending, default: "first.example"])
        #expect((vm.report.offer != nil) == ["stop", "leave"].contains(ending))
        #expect(log.entries.map(\.result) == ["Route unknown"])
        service.tearDown()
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
