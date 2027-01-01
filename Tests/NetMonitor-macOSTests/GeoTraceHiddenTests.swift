import AppKit
import Foundation
import MapKit
import NetMonitorCore
import SwiftUI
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

    /// On the page's real map, moved as a user moves it. That map asks Apple for tiles, so this isn't in the default run (#985).
    @Test(.liveNetwork, .serialized, .timeLimit(.minutes(2)), arguments: ["nothing", "drag", "double-click"]) @MainActor
    func aLateHopMovesTheMapOnlyIfTheUserHasNot(move: String) async throws {
        let (late, release) = AsyncStream<Void>.makeStream()
        HostedWindow.readTextAsAccessibility(true)
        let hosted = HostedWindow()
        defer {
            release.finish()
            hosted.close()
            HostedWindow.readTextAsAccessibility(false)
        }
        hosted.show(GeoTraceView(tracerouteService: ThreeHops(), geoLocationService: LatePlace(late: late)))
        try await HostedWindow.waitUntil("the host field") { hosted.textField != nil }
        hosted.window.makeFirstResponder(hosted.textField)
        (hosted.window.firstResponder as? NSTextView)?.insertText("route.example", replacementRange: NSRange(location: 0, length: 0))
        func trace() { _ = hosted.element("geoTrace_button_trace")?.perform(NSSelectorFromString("accessibilityPerformPress")) }
        try await HostedWindow.waitUntil("Trace is enabled") {
            hosted.element("geoTrace_button_trace")?.value(forKey: "accessibilityEnabled") as? Bool == true
        }
        trace()
        func find(_ view: NSView) -> MKMapView? { view as? MKMapView ?? view.subviews.lazy.compactMap(find).first }
        let map = try #require(hosted.window.contentView.flatMap(find))
        func shows(_ longitude: Double, span: Double) -> Bool {
            abs(map.region.center.longitude - longitude) < 0.5 && abs(map.region.span.longitudeDelta - span) < 0.5
        }
        try await HostedWindow.waitUntil("the map fits the first two hops") { map.annotations.count == 2 && shows(5, span: 16) }

        // Away from the hops. Sent to this window only: the real pointer stays where it is.
        let start = map.convert(NSPoint(x: map.bounds.midX + 150, y: map.bounds.midY + 120), to: nil)
        func send(_ type: NSEvent.EventType, x: CGFloat = 0, clicks: Int = 1) async throws {
            try hosted.window.sendEvent(#require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: start.x + x, y: start.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: hosted.window.windowNumber, context: nil, eventNumber: clicks, clickCount: clicks, pressure: 1
            )))
            try await Task.sleep(for: .milliseconds(20))
        }
        if move == "drag" {
            try await send(.leftMouseDown)
            for step in 1 ... 15 { try await send(.leftMouseDragged, x: CGFloat(-15 * step)) }
            try await send(.leftMouseUp, x: -225)
        } else if move == "double-click" {
            for click in 1 ... 2 {
                try await send(.leftMouseDown, clicks: click)
                try await send(.leftMouseUp, clicks: click)
            }
        }
        if move != "nothing" { try await HostedWindow.waitUntil("the \(move) moves the map") { !shows(5, span: 16) } }
        // The map glides on after a gesture, and a new trace started meanwhile can stay where it comes to rest.
        var before: MKCoordinateRegion
        repeat {
            before = map.region
            try await Task.sleep(for: .seconds(1))
        } while !shows(before.center.longitude, span: before.span.longitudeDelta)

        release.finish()
        // The page moves the camera in the same update that adds the hop.
        try await HostedWindow.waitUntil("the late hop is on the map") { map.annotations.count == 3 }
        if move == "nothing" {
            try await HostedWindow.waitUntil("the map fits all three") { shows(60, span: 170) }
        } else {
            #expect(shows(before.center.longitude, span: before.span.longitudeDelta))
        }
        trace()
        try await HostedWindow.waitUntil("a new trace fits again") { map.annotations.count == 3 && shows(60, span: 170) }
    }
}

/// A trace of three hops that has ended.
private final class ThreeHops: TracerouteServiceProtocol {
    func trace(host _: String, maxHops _: Int?, timeout _: TimeInterval?) async -> AsyncStream<TraceEvent> {
        AsyncStream { stream in
            for hop in 1 ... 3 { stream.yield(.hop(TracerouteHop(hopNumber: hop, ipAddress: "192.0.2.\(hop)", times: [1]))) }
            stream.finish()
        }
    }

    func traceRemotely(host _: String, maxHops _: Int) async -> RemoteTrace { .notSent }
    func stop() async {}
}

/// Puts the hops at 0, 10 and 120 degrees east, the third once `late` ends.
private final class LatePlace: GeoLocationServiceProtocol {
    private let late: AsyncStream<Void>
    init(late: AsyncStream<Void>) { self.late = late }

    func lookup(ip: String) async throws -> GeoLocation {
        if ip.hasSuffix(".3") { for await _ in late {} }
        let longitude: Double = ip.hasSuffix(".1") ? 0 : ip.hasSuffix(".2") ? 10 : 120
        return GeoLocation(ip: ip, country: "Testland", countryCode: "TL", region: "", city: "City", latitude: 20, longitude: longitude)
    }
}
