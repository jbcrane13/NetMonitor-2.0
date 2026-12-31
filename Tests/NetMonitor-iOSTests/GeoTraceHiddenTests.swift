import Foundation
import Testing
@testable import NetMonitor_iOS

/// Geo Trace isn't offered while it has no location provider (#1083). Its destination is gone from
/// `ToolDestination`, so no link in the app can open it either.
@Suite("Geo Trace isn't offered (#1083)")
@MainActor
struct GeoTraceHiddenTests {
    @Test func theToolsGridOffersTracerouteAndNotGeoTrace() {
        let names = ToolsGridSection().categorizedTools.flatMap(\.tools).map(\.name)
        #expect(names.contains("Traceroute"))
        #expect(!names.contains("Geo Trace"))
    }

    /// The old provider was the only reason for one.
    @Test func theAppAllowsNoSiteOverPlainHTTP() {
        // The app's own Info.plist, not a test bundle's.
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") != nil)
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") == nil)
    }
}
