import Foundation
import Testing
@testable import NetMonitor_macOS

/// Geo Trace isn't offered while it has no location provider (#1083). It is gone from `NetworkTool`,
/// so nothing in the app can select it either.
@Suite("Geo Trace isn't offered (#1083)")
struct GeoTraceHiddenTests {
    @Test func theToolsGridOffersTracerouteAndNotGeoTrace() {
        let tools = ToolCategory.allCases.flatMap { $0.tools(showsAsk: true) }
        #expect(tools.contains(.traceroute))
        #expect(!NetworkTool.allCases.map(\.rawValue).contains("Geo Trace"))
        #expect(Set(tools) == Set(NetworkTool.allCases))
    }

    /// The old provider was the only reason for one.
    @Test func theAppAllowsNoSiteOverPlainHTTP() {
        // The app's own Info.plist, not a test bundle's.
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") != nil)
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") == nil)
    }
}
