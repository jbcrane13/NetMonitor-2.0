import Foundation
import SwiftUI
import CoreLocation
import NetMonitorCore

/// A single hop enriched with geolocation data.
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
        if avg < 50 {
            return .green
        }
        if avg < 150 {
            return .yellow
        }
        return .red
    }
}

/// Combines traceroute hops with IP geolocation to build a map-ready data model.
@MainActor
@Observable
final class GeoTraceViewModel {

    // MARK: - Input

    var host: String = "" {
        didSet {
            let trimmed = host.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                TargetManager.shared.currentTarget = trimmed
            }
        }
    }

    // MARK: - State

    var isRunning: Bool = false
    var hops: [GeoTraceHop] = []
    /// The host `hops` were traced to; `host` may have been edited since.
    private(set) var tracedHost = ""
    var selectedHop: GeoTraceHop?
    var errorMessage: String?

    // MARK: - Dependencies

    private let tracerouteService: any TracerouteServiceProtocol
    private let geoLocationService: any GeoLocationServiceProtocol
    private let activityLog: ToolActivityLog
    private var traceTask: Task<Void, Never>?
    /// The place lookups still in flight, by hop. They outlive the trace: the last hop's
    /// starts just before the hop stream ends.
    private var placeLookups: [UUID: Task<Void, Never>] = [:]

    init(
        tracerouteService: any TracerouteServiceProtocol = UITestGeoTrace.tracerouteService ?? TracerouteService(),
        geoLocationService: any GeoLocationServiceProtocol = UITestGeoTrace.geoLocationService ?? GeoLocationService(),
        activityLog: ToolActivityLog = .shared
    ) {
        self.tracerouteService = tracerouteService
        self.geoLocationService = geoLocationService
        self.activityLog = activityLog
    }

    // MARK: - Computed

    /// What the "Explain" card explains: the finished result on screen (#448). Nil until every
    /// place lookup has ended too: a place that arrived later would change the result, and the
    /// card drops an explanation of a result that changed (#723).
    var insightRequest: InsightRequest? {
        guard !isRunning, placeLookups.isEmpty, !hops.isEmpty else { return nil }
        let places = hops.reduce(into: [Int: String]()) { places, hop in
            if let location = hop.location {
                places[hop.hop.hopNumber] = "\(location.city), \(location.country)"
            }
        }
        return ToolInsightBuilder.traceroute(host: tracedHost, hops: hops.map(\.hop), places: places)
    }

    var canTrace: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty && !isRunning
    }

    var locatedHops: [GeoTraceHop] {
        hops.filter { $0.location != nil }
    }

    var mapCoordinates: [CLLocationCoordinate2D] {
        locatedHops.compactMap(\.coordinate)
    }

    // MARK: - Actions

    func startTrace() {
        guard canTrace else { return }
        clearResults()
        isRunning = true

        let trimmedHost = host.trimmingCharacters(in: .whitespaces)
        tracedHost = trimmedHost

        traceTask = Task {
            // Stopped before it started: nothing is sent.
            guard !Task.isCancelled else { return }
            let stream = await tracerouteService.trace(host: trimmedHost, maxHops: 30, timeout: nil)

            for await case .hop(let hop) in stream {
                guard !Task.isCancelled else { break }
                let geoHop = GeoTraceHop(hop: hop)
                hops.append(geoHop)

                if let ip = hop.ipAddress, !hop.isTimeout {
                    let hopId = geoHop.id
                    placeLookups[hopId] = Task {
                        if let location = try? await geoLocationService.lookup(ip: ip) {
                            if let idx = hops.firstIndex(where: { $0.id == hopId }) {
                                hops[idx].location = location
                            }
                        }
                        placeLookups[hopId] = nil
                    }
                }
            }

            // A stopped trace was logged by `stopTrace`; what is on screen now may be the next one's (#751).
            guard !Task.isCancelled else { return }
            isRunning = false
            activityLog.add(
                tool: "Geo Trace",
                target: trimmedHost,
                result: "\(hops.count) hops",
                success: !hops.isEmpty
            )
        }
    }

    func stopTrace() {
        traceTask?.cancel()
        traceTask = nil
        // Cancelling the task ends this trace only; `stop()` could end the next one (#751).
        if isRunning { activityLog.add(tool: "Geo Trace", target: tracedHost, result: "\(hops.count) hops", success: !hops.isEmpty) }
        isRunning = false
    }

    func selectHop(_ hop: GeoTraceHop) {
        selectedHop = (selectedHop?.id == hop.id) ? nil : hop
    }

    func clearResults() {
        // Their hops are going, so their answers have nowhere to land.
        placeLookups.values.forEach { $0.cancel() }
        placeLookups.removeAll()
        hops.removeAll()
        selectedHop = nil
        errorMessage = nil
    }
}
