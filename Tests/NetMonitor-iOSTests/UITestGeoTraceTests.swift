import Testing
@testable import NetMonitor_iOS
import NetMonitorCore

/// The stand-ins behind the Geo Trace UI tests (#723) drive the real view model to a result
/// with a place for every hop, and stay out of the way outside a UI test.
@Suite("Geo Trace UI-test stand-ins")
@MainActor
struct UITestGeoTraceTests {
    @Test func theStandInsAreOffOutsideAUITest() {
        #expect(!UITestGeoTrace.isActive)
        #expect(UITestGeoTrace.tracerouteService == nil)
        #expect(UITestGeoTrace.geoLocationService == nil)
        #expect(UITestGeoTrace.insightService == nil)
    }

    @Test func theStandInsGiveATraceWithAPlaceForEveryHop() async {
        let viewModel = GeoTraceViewModel(
            tracerouteService: UITestGeoTrace.FakeTraceroute(),
            geoLocationService: UITestGeoTrace.FakeGeoLocation(delay: .milliseconds(20))
        )
        viewModel.host = "example.com"
        viewModel.startTrace()
        await waitUntil { viewModel.insightRequest != nil }

        #expect(viewModel.hops.map(\.hop.hopNumber) == [1, 2, 3])
        #expect(viewModel.hops.map { $0.location?.city } == ["Austin", "Dallas", "Chicago"])
    }

    @Test func anAddressWithoutAPlaceFails() async {
        await #expect(throws: GeoLocationError.self) {
            try await UITestGeoTrace.FakeGeoLocation(delay: .zero).lookup(ip: "192.0.2.200", in: GeoTraceContext())
        }
    }
}
