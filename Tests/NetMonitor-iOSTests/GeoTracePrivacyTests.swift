import Foundation
import Synchronization
import Testing
@testable import NetMonitor_iOS
@testable import NetMonitorCore

/// Geo Trace shows every hop but asks the geolocation provider only about public ones
/// (#747 round 5). The real `GeoLocationService` runs against a per-session stub.
@Suite("Geo Trace keeps local hops on the device (#747)")
@MainActor
struct GeoTracePrivacyTests {

    /// A session that counts what it is asked. Nonisolated: the stub answers off the main actor.
    nonisolated private static func countingSession() -> (session: URLSession, requests: @Sendable () -> [String]) {
        let urls = Mutex<[String]>([])
        let session = MockURLProtocol.makeSession { request in
            urls.withLock { $0.append(request.url?.absoluteString ?? "") }
            let body = #"{"status":"success","country":"Testland","countryCode":"TL","region":"T","city":"Test","lat":1,"lon":2}"#
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: 200, httpVersion: nil, headerFields: nil)
            return (response ?? HTTPURLResponse(), Data(body.utf8))
        }
        return (session, { urls.withLock { $0 } })
    }

    /// The device's networks are given to the service, so the test doesn't depend on what
    /// interfaces the simulator or its host happens to have.
    nonisolated private static let privateWiFi = NetworkUtilities.LocalNetworks(records: [
        .init(family: AF_INET, address: [192, 168, 1, 20], netmask: [255, 255, 255, 0])
    ])
    /// Wi-Fi numbered from public space: 8.8.4.20/24.
    nonisolated private static let publicWiFi = NetworkUtilities.LocalNetworks(records: [
        .init(family: AF_INET, address: [8, 8, 4, 20], netmask: [255, 255, 255, 0])
    ])

    /// Traces `addresses` as the hops of a route to the last of them, and returns each
    /// hop's country and what the provider was asked.
    private func places(
        of addresses: [String], on networks: NetworkUtilities.LocalNetworks
    ) async -> (countries: [String?], requests: [String]) {
        let (session, requests) = Self.countingSession()
        let traceroute = MockTracerouteService()
        traceroute.mockHops = addresses.enumerated().map { index, address in
            TracerouteHop(hopNumber: index + 1, ipAddress: address, hostname: nil, times: [1], isTimeout: false)
        }
        let viewModel = GeoTraceViewModel(
            tracerouteService: traceroute, geoLocationService: GeoLocationService(session: session, networks: { networks })
        )
        viewModel.host = addresses.last ?? ""

        viewModel.startTrace()
        // The trace is over and the public hop, the last to be looked up, has its place.
        await waitUntil({ !viewModel.isRunning && viewModel.hops.last?.location != nil }, timeout: .seconds(5))
        #expect(!viewModel.isRunning)
        #expect(viewModel.hops.map(\.hop.ipAddress) == addresses)
        return (viewModel.hops.map { $0.location?.country }, requests())
    }

    @Test("a route through the router and a carrier hop to a public target looks up only the public hop")
    func onlyPublicHopsAreLookedUp() async {
        let (countries, requests) = await places(of: ["192.168.1.1", "100.64.0.1", "8.8.8.8"], on: Self.privateWiFi)

        #expect(countries == [nil, nil, "Testland"])
        #expect(requests.count == 1)
        #expect(requests.allSatisfy { $0.contains("/8.8.8.8?") })
    }

    /// The router and a neighbour have public numbers, and are still this device's own network.
    @Test("on Wi-Fi numbered from public space, hops on that network are not looked up")
    func publicNumberedLocalHopsAreNotLookedUp() async {
        let (countries, requests) = await places(of: ["8.8.4.1", "8.8.4.9", "8.8.8.8"], on: Self.publicWiFi)

        #expect(countries == [nil, nil, "Testland"])
        #expect(requests.count == 1)
        #expect(requests.allSatisfy { $0.contains("/8.8.8.8?") })
    }

    /// Records what Geo Trace asks of its geolocation service, in order.
    private final class RecordingGeoLocation: GeoLocationServiceProtocol, @unchecked Sendable {
        let calls = Mutex<[String]>([])

        func beginTrace() async -> GeoTraceContext {
            calls.withLock { $0.append("beginTrace") }
            return GeoTraceContext()
        }

        func lookup(ip: String, in _: GeoTraceContext) async throws -> GeoLocation {
            calls.withLock { $0.append("lookup \(ip)") }
            throw GeoLocationError.notPublic
        }
    }

    /// The service can only keep a trace's local hops unasked after the device moves if it
    /// is told when each trace starts.
    @Test("each trace is announced to the geolocation service before any of its hops is looked up")
    func traceIsAnnouncedBeforeItsLookups() async {
        let recorder = RecordingGeoLocation()
        let traceroute = MockTracerouteService()
        traceroute.mockHops = [TracerouteHop(hopNumber: 1, ipAddress: "8.8.8.8", hostname: nil, times: [1], isTimeout: false)]
        let viewModel = GeoTraceViewModel(tracerouteService: traceroute, geoLocationService: recorder)
        viewModel.host = "8.8.8.8"

        for _ in 0 ..< 2 {
            viewModel.startTrace()
            await waitUntil({ !viewModel.isRunning && recorder.calls.withLock { $0.last } == "lookup 8.8.8.8" }, timeout: .seconds(5))
            recorder.calls.withLock { $0.append("-") }
        }

        #expect(recorder.calls.withLock { $0 } == ["beginTrace", "lookup 8.8.8.8", "-", "beginTrace", "lookup 8.8.8.8", "-"])
    }

    /// The service as the app makes it, reading this simulator's real interfaces. Whatever
    /// they are, a private hop is never asked about.
    @Test("with this device's real interfaces, private hops are never looked up")
    func realInterfacesKeepPrivateHopsHere() async {
        let (session, requests) = Self.countingSession()
        let service = GeoLocationService(session: session)

        for address in ["192.168.1.1", "100.64.0.1", "10.0.0.1"] {
            _ = try? await service.lookup(ip: address)
        }

        #expect(requests().isEmpty)
    }
}
