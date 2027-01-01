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

    @Test(.timeLimit(.minutes(2))) @MainActor func aLateHopKeepsThePanAndANewTraceFitsAgain() async throws {
        let (lateHop, release) = AsyncStream<Void>.makeStream()
        let hosted = HostedWindow()
        HostedWindow.readTextAsAccessibility(true)
        defer {
            release.finish()
            hosted.close()
            HostedWindow.readTextAsAccessibility(false)
        }
        let pan = MKCoordinateRegion(center: .init(latitude: 20, longitude: 80), span: .init(latitudeDelta: 8, longitudeDelta: 8))
        var page = GeoTraceView()
        page.fixture = (("route.example", {
            AsyncStream { stream in
                for hop in 1 ... 3 {
                    stream.yield(.hop(TracerouteHop(hopNumber: hop, ipAddress: "192.0.2.\(hop)", times: [1])))
                }
                stream.finish()
            }
        }), { ip in
            if ip.hasSuffix(".3") { for await _ in lateHop { break } }
            let longitude: Double = ip.hasSuffix(".1") ? 0 : (ip.hasSuffix(".2") ? 10 : 120)
            return GeoLocation(ip: ip, country: "Example", countryCode: "XX", region: "", city: "Fixture", latitude: 20, longitude: longitude)
        }, { camera in
            AnyView(VStack {
                Button("Pan") { camera.wrappedValue = .region(pan) }
                    .accessibilityIdentifier("geoTrace_button_fixturePan")
                Text(camera.wrappedValue.region.map { "Camera \(Int($0.center.longitude))" } ?? "Automatic camera")
            }.accessibilityElement(children: .contain))
        }, { $0.region?.center.longitude == pan.center.longitude })
        hosted.show(page)

        func press(_ id: String) throws {
            let button = try #require(hosted.element(id))
            _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
        }
        func waitFor(_ text: String) async throws {
            try await HostedWindow.waitUntil("shows \(text)") { hosted.texts.contains(text) }
        }
        try await waitFor("route.example")
        try press("geoTrace_button_trace")
        try await waitFor("2/3 hops located")
        try await waitFor("Camera 5")
        try press("geoTrace_button_fixturePan")
        try await waitFor("Camera 80")
        release.finish()
        try await waitFor("3/3 hops located")
        try #require(hosted.texts.contains("Camera 80"))
        let view = try #require(hosted.window.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try Attachment.record(Array(#require(bitmap.representation(using: .png, properties: [:]))), named: "1016-late-hop.png")
        try press("geoTrace_button_trace")
        try await waitFor("Camera 60")
        try await waitFor("3/3 hops located")
        try press("geoTrace_button_clear")
        try await waitFor("Automatic camera")
    }
}
