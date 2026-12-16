import Foundation
import NetMonitorCore
import Synchronization
import Testing
@testable import NetMonitor_iOS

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

    @Test("a route through the router and a carrier hop to a public target looks up only the public hop")
    func onlyPublicHopsAreLookedUp() async {
        let (session, requests) = Self.countingSession()
        let traceroute = MockTracerouteService()
        traceroute.mockHops = ["192.168.1.1", "100.64.0.1", "8.8.8.8"].enumerated().map { index, address in
            TracerouteHop(hopNumber: index + 1, ipAddress: address, hostname: nil, times: [1], isTimeout: false)
        }
        let viewModel = GeoTraceViewModel(tracerouteService: traceroute, geoLocationService: GeoLocationService(session: session))
        viewModel.host = "8.8.8.8"

        viewModel.startTrace()
        // Every lookup has settled when the trace is over and the public hop has its place.
        let deadline = ContinuousClock.now + .seconds(5)
        while viewModel.isRunning || viewModel.hops.last?.location == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        try? await Task.sleep(for: .milliseconds(200))

        #expect(viewModel.hops.map(\.hop.ipAddress) == ["192.168.1.1", "100.64.0.1", "8.8.8.8"])
        #expect(viewModel.hops.map { $0.location?.country } == [nil, nil, "Testland"])
        #expect(requests().count == 1)
        #expect(requests().allSatisfy { $0.contains("/8.8.8.8?") })
    }
}
