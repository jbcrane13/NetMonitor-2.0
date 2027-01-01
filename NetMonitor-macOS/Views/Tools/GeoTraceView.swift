import SwiftUI
import MapKit
import CoreLocation
import NetMonitorCore

/// macOS GeoTrace — visual traceroute on a world map.
/// No screen opens it while `GeoLocationService` has no provider: the map would stay empty (#1083).
struct GeoTraceView: View {
    /// `hops` puts a finished trace on the map; tests use it.
    init(hops: [GeoTraceHop] = []) {
        _hops = State(initialValue: hops)
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var host = ""
    @State private var isRunning = false
    @State private var hops: [GeoTraceHop]
    /// The host `hops` were traced to; `host` may have been edited since.
    @State private var tracedHost = ""
    @State private var selectedHop: GeoTraceHop?
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var traceTask: Task<Void, Never>?

    @State private var tracerouteService = TracerouteService()
    @State private var geoService = GeoLocationService()

    typealias Fixture = (route: (host: String, trace: () -> AsyncStream<TraceEvent>), lookup: (String) async throws -> GeoLocation,
                         map: (Binding<MapCameraPosition>) -> AnyView, positionedByUser: (MapCameraPosition) -> Bool)
    var fixture: Fixture?

    var body: some View {
        ToolSheetContainer(
            title: "Geo Trace",
            iconName: "map",
            closeAccessibilityID: "geoTrace_button_close",
            inputArea: { inputArea },
            outputArea: { mapArea },
            footerContent: { footer }
        )
        .explaining(insightRequest, screen: "geoTrace")
        .onAppear { if let fixture { host = fixture.route.host } }
        .onDisappear {
            traceTask?.cancel()
            traceTask = nil
        }
    }

    // MARK: - Input Area

    private var inputArea: some View {
        HStack(spacing: 12) {
            TextField("Hostname or IP address", text: $host)
                .textFieldStyle(.roundedBorder)
                .onSubmit { runTrace() }
                .disabled(isRunning)
                .accessibilityIdentifier("geoTrace_textfield_host")

            Button(isRunning ? "Stop" : "Trace") {
                if isRunning {
                    stopTrace()
                } else {
                    runTrace()
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(host.isEmpty && !isRunning)
            .accessibilityIdentifier("geoTrace_button_trace")
        }
        .padding()
    }

    // MARK: - Map Area

    private var mapArea: some View {
        ZStack {
            (fixture?.map($cameraPosition) ?? AnyView(Map(position: $cameraPosition) {
                ForEach(hops) { hop in
                    if let coord = hop.coordinate {
                        Annotation("", coordinate: coord, anchor: .center) {
                            Button {
                                selectedHop = (selectedHop?.id == hop.id) ? nil : hop
                            } label: {
                                macHopAnnotation(hop)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Hop \(hop.hop.hopNumber)")
                            .accessibilityIdentifier("geoTrace_label_hopAnnotation\(hop.hop.hopNumber)")
                        }
                        .annotationTitles(.hidden)
                    }
                }

                if locatedHops.count > 1 {
                    MapPolyline(coordinates: mapCoordinates)
                        .stroke(.blue.opacity(0.7), lineWidth: 2)
                }
            }))
            .accessibilityIdentifier("geoTrace_label_map")

            if let hop = selectedHop {
                hopPopup(hop)
            }

            if hops.isEmpty && !isRunning {
                Text("Enter a hostname to trace its route on the map")
                    .foregroundStyle(MacTheme.Colors.labelTertiary)
            }
        }
    }

    private var hopAnnotationOutlineColor: Color {
        colorScheme == .dark ? .white : .black.opacity(0.75)
    }

    private func macHopAnnotation(_ hop: GeoTraceHop) -> some View {
        ZStack {
            Circle()
                .fill(hop.latencyColor.opacity(0.3))
                .frame(width: selectedHop?.id == hop.id ? 28 : 20)
            Circle()
                .fill(hop.latencyColor)
                .frame(width: selectedHop?.id == hop.id ? 14 : 10)
                .overlay(Circle().stroke(MacTheme.Colors.crystalBorder, lineWidth: 1.5))
        }
        .animation(.easeInOut(duration: 0.15), value: selectedHop?.id == hop.id)
    }

    private func hopPopup(_ hop: GeoTraceHop) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Hop \(hop.hop.hopNumber)")
                    .font(.headline)
                Spacer()
                Button { selectedHop = nil } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(MacTheme.Colors.labelTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("geoTrace_button_popupClose")
            }
            if let ip = hop.hop.ipAddress {
                Text(ip)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
            }
            if let loc = hop.location {
                Text("\(loc.city), \(loc.country)")
                    .font(.caption)
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
            }
            if let avg = hop.hop.averageTime {
                Text(String(format: "%.1f ms", avg))
                    .font(.caption)
                    .foregroundStyle(hop.latencyColor)
            }
        }
        .padding(12)
        .frame(width: 220)
        .macGlassCard(cornerRadius: 10, padding: 0, showBorder: true)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// What the "Explain" strip explains: the finished result on screen (#448).
    private var insightRequest: InsightRequest? {
        guard !isRunning, !hops.isEmpty else { return nil }
        let places = hops.reduce(into: [Int: String]()) { places, hop in
            if let location = hop.location {
                places[hop.hop.hopNumber] = "\(location.city), \(location.country)"
            }
        }
        return ToolInsightBuilder.traceroute(host: tracedHost, hops: hops.map(\.hop), places: places)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            if isRunning {
                ProgressView().scaleEffect(0.7)
                Text("Tracing route to \(host)… \(hops.count) hops")
                    .foregroundStyle(MacTheme.Colors.labelSecondary)
            } else if !hops.isEmpty {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(MacTheme.Colors.success)
                Text("\(locatedHops.count)/\(hops.count) hops located").foregroundStyle(MacTheme.Colors.labelSecondary)
            } else {
                Text("Trace the geographic path to any host").foregroundStyle(MacTheme.Colors.labelSecondary)
            }

            Spacer()

            if !hops.isEmpty && !isRunning {
                Button("Clear") {
                    hops.removeAll()
                    selectedHop = nil
                    cameraPosition = .automatic
                }
                .accessibilityIdentifier("geoTrace_button_clear")
            }
        }
        .padding()
    }

    // MARK: - Computed

    private var locatedHops: [GeoTraceHop] { hops.filter { $0.location != nil } }
    private var mapCoordinates: [CLLocationCoordinate2D] { locatedHops.compactMap(\.coordinate) }

    // MARK: - Actions

    private func runTrace() {
        guard !host.isEmpty else { return }
        isRunning = true
        hops.removeAll()
        selectedHop = nil
        cameraPosition = .automatic

        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        tracedHost = trimmed
        traceTask = Task {
            // Stopped before it started: nothing is sent (#751).
            guard !Task.isCancelled else { return }
            let stream = if let fixture { fixture.route.trace() } else { await tracerouteService.trace(host: trimmed, maxHops: 30) }
            for await case .hop(let hop) in stream {
                guard !Task.isCancelled else { break }
                let geoHop = GeoTraceHop(hop: hop)
                hops.append(geoHop)

                if let ip = hop.ipAddress, !hop.isTimeout {
                    let hopId = geoHop.id
                    Task {
                        if let location = try? await (fixture?.lookup ?? geoService.lookup)(ip) {
                            if let idx = hops.firstIndex(where: { $0.id == hopId }) {
                                hops[idx].location = location
                            }
                            fitMapToHops()
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            isRunning = false
        }
    }

    private func stopTrace() {
        traceTask?.cancel()
        traceTask = nil
        // Cancelling the task ends this trace only; `stop()` could end the next one (#751).
        isRunning = false
    }

    private func fitMapToHops() {
        let coords = mapCoordinates
        guard coords.count > 1, !(fixture?.positionedByUser(cameraPosition) ?? cameraPosition.positionedByUser) else { return }
// swiftlint:disable:next force_unwrapping
        let minLat = coords.map(\.latitude).min()!
// swiftlint:disable:next force_unwrapping
        let maxLat = coords.map(\.latitude).max()!
// swiftlint:disable:next force_unwrapping
        let minLon = coords.map(\.longitude).min()!
// swiftlint:disable:next force_unwrapping
        let maxLon = coords.map(\.longitude).max()!
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2)
        let span = MKCoordinateSpan(latitudeDelta: (maxLat - minLat) * 1.4 + 2, longitudeDelta: (maxLon - minLon) * 1.4 + 2)
        cameraPosition = .region(MKCoordinateRegion(center: center, span: span))
    }
}

// MARK: - GeoTraceHop (macOS local copy)

struct GeoTraceHop: Identifiable {
    let id: UUID
    let hop: TracerouteHop
    var location: GeoLocation?

    init(hop: TracerouteHop) {
        self.id = hop.id
        self.hop = hop
    }

    var coordinate: CLLocationCoordinate2D? {
        guard let loc = location else { return nil }
        return CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude)
    }

    var latencyColor: Color {
        guard let avg = hop.averageTime else { return .gray }
        return MacTheme.Colors.latencyColor(ms: avg)
    }
}

#Preview { GeoTraceView() }
