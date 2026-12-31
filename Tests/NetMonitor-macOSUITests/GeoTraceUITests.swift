import XCTest

/// Geo Trace isn't offered while it has no location provider (#1083). TracerouteToolPageTests covers
/// Traceroute: in this version a real trace to this Mac asks check-host.net.
@MainActor
final class GeoTraceUITests: MacOSUITestCase {
    func testToolsDoNotOfferGeoTrace() {
        navigateToSidebar("tools")
        // The grid is lazy and Actions comes last, so in a short window its cards don't exist until it is scrolled to.
        let neighbour = ui("tools_card_wake_on_lan").firstMatch
        for _ in 0 ..< 5 where !(neighbour.waitForExistence(timeout: 2) && neighbour.isHittable) {
            ui("contentView_nav_tools").firstMatch.scroll(byDeltaX: 0, deltaY: -400)
        }
        XCTAssertTrue(neighbour.exists && neighbour.isHittable, "Wake on LAN, its neighbour, should be on screen")
        XCTAssertFalse(ui("tools_card_geo_trace").firstMatch.exists, "Geo Trace should have no card")
        XCTAssertFalse(app.staticTexts["Geo Trace"].exists, "Nothing should be called Geo Trace")
        captureScreenshot(named: "Tools_WithoutGeoTrace")
    }
}
