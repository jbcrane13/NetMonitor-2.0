import Foundation
import Testing
@testable import NetMonitor_iOS
import NetMonitorCore

/// The result Geo Trace offers to explain must not change after it is offered (#723): each
/// hop's place arrives after the trace itself has ended, and a changed result takes the
/// explanation off the screen.
@Suite("Geo Trace explanation waits for the places")
@MainActor
struct GeoTraceInsightSettlingTests {
    /// New hops each time, as a real trace gives: a hop's id is made with it.
    private var hops: [TracerouteHop] {
        [
            TracerouteHop(hopNumber: 1, ipAddress: "192.0.2.1", times: [1.2]),
            TracerouteHop(hopNumber: 2, ipAddress: "198.51.100.7", times: [18.4])
        ]
    }

    private func makeViewModel(geo: GatedGeoLocationService, traceroute: MockTracerouteService = MockTracerouteService()) -> GeoTraceViewModel {
        traceroute.mockHops = hops
        let viewModel = GeoTraceViewModel(tracerouteService: traceroute, geoLocationService: geo)
        viewModel.host = "example.com"
        return viewModel
    }

    @Test("nothing is offered while a place lookup is in flight; then one result with every place")
    func theResultIsOfferedOnceThePlacesSettle() async {
        let geo = GatedGeoLocationService()
        let viewModel = makeViewModel(geo: geo)
        viewModel.startTrace()
        await waitUntil { !viewModel.isRunning && geo.waiting == 2 }

        #expect(viewModel.hops.count == 2)
        #expect(viewModel.insightRequest == nil)

        geo.release("192.0.2.1")
        await waitUntil { viewModel.hops.first?.location != nil }
        #expect(viewModel.insightRequest == nil)

        geo.release("198.51.100.7")
        await waitUntil { viewModel.insightRequest != nil }
        let facts = viewModel.insightRequest?.facts ?? []
        #expect(facts.count(where: { $0.contains("Mountain View, United States") }) == 2)
    }

    @Test("a lookup that fails still settles")
    func aFailedLookupSettles() async {
        let geo = GatedGeoLocationService()
        let viewModel = makeViewModel(geo: geo)
        viewModel.startTrace()
        await waitUntil { !viewModel.isRunning && geo.waiting == 2 }

        geo.release("192.0.2.1", failing: true)
        geo.release("198.51.100.7")
        await waitUntil { viewModel.insightRequest != nil }

        #expect(viewModel.insightRequest != nil)
        #expect(viewModel.hops.map { $0.location != nil } == [false, true])
    }

    @Test("lookups left over from a cleared trace don't hold back the next one")
    func aClearedTraceDoesNotBlockTheNext() async {
        let geo = GatedGeoLocationService()
        let traceroute = MockTracerouteService()
        let viewModel = makeViewModel(geo: geo, traceroute: traceroute)
        viewModel.startTrace()
        await waitUntil { !viewModel.isRunning && geo.waiting == 2 }

        // Trace again with the first trace's lookups still unanswered.
        traceroute.mockHops = hops
        viewModel.startTrace()
        await waitUntil { !viewModel.isRunning && geo.waiting == 2 && geo.started == 4 }
        #expect(geo.waiting == 2)
        #expect(viewModel.insightRequest == nil)
        geo.release("192.0.2.1")
        geo.release("198.51.100.7")
        await waitUntil { viewModel.insightRequest != nil }

        #expect(viewModel.insightRequest != nil)
        #expect(viewModel.hops.count == 2)
        #expect(viewModel.hops.allSatisfy { $0.location != nil })
    }
}

/// Answers a lookup only when the test releases its address. A cancelled lookup throws.
private final class GatedGeoLocationService: GeoLocationServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(ip: String, id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var count = 0

    /// Lookups waiting for `release`.
    var waiting: Int { lock.withLock { pending.count } }
    /// Lookups ever started.
    var started: Int { lock.withLock { count } }

    func beginTrace() async -> GeoTraceContext { GeoTraceContext() }

    func lookup(ip: String, in _: GeoTraceContext) async throws -> GeoLocation {
        let id = UUID()
        let succeeds = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    count += 1
                    pending.append((ip, id, continuation))
                }
            }
        } onCancel: {
            take { $0.id == id }.forEach { $0.continuation.resume(returning: false) }
        }
        guard succeeds, !Task.isCancelled else { throw GeoLocationError.lookupFailed("Mock failure") }
        return GeoLocation(
            ip: ip, country: "United States", countryCode: "US", region: "California", city: "Mountain View",
            latitude: 37.386, longitude: -122.0838, isp: nil
        )
    }

    /// Answers every waiting lookup of `ip`.
    func release(_ ip: String, failing: Bool = false) {
        take { $0.ip == ip }.forEach { $0.continuation.resume(returning: !failing) }
    }

    private func take(
        _ matches: ((ip: String, id: UUID, continuation: CheckedContinuation<Bool, Never>)) -> Bool
    ) -> [(ip: String, id: UUID, continuation: CheckedContinuation<Bool, Never>)] {
        lock.withLock {
            let taken = pending.filter(matches)
            pending.removeAll(where: matches)
            return taken
        }
    }
}
