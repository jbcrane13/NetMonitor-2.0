import Foundation
import NetMonitorCore

/// Stand-in services for the Traceroute UI tests, chosen with `UITEST_GEOTRACE=1` in a Debug
/// build: a three-hop trace and a model that answers at once with `answer`. The places are for Geo
/// Trace's own unit tests: no screen opens it now (#1083).
enum UITestGeoTrace {
    static let isActive: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--uitesting") && ProcessInfo.processInfo.environment["UITEST_GEOTRACE"] == "1"
        #else
        false
        #endif
    }()

    static var tracerouteService: (any TracerouteServiceProtocol)? { isActive ? FakeTraceroute() : nil }
    static var geoLocationService: (any GeoLocationServiceProtocol)? { isActive ? FakeGeoLocation() : nil }
    static var insightService: (any InsightServiceProtocol)? { isActive ? FixedAnswerInsightService(answer: answer) : nil }

    /// Four sentences, long enough to be cut short where the card has too little room.
    static let answer = "The trace reached the destination in three hops, so the path from this network is working. "
        + "The first hop is your own router, and it answered quickly. "
        + "The middle hop belongs to a carrier along the way, and its delay is normal for that distance. "
        + "Nothing on this path points to a problem with your connection."

    /// How long each place takes: well past the end of the trace.
    static let placeDelay: Duration = .seconds(4)

    /// New hops for each trace, as a real trace gives: a hop's id is made with it.
    static var hops: [TracerouteHop] {
        [
            TracerouteHop(hopNumber: 1, ipAddress: "192.0.2.1", times: [2.1]),
            TracerouteHop(hopNumber: 2, ipAddress: "198.51.100.7", times: [18.4]),
            TracerouteHop(hopNumber: 3, ipAddress: "203.0.113.9", times: [31.0])
        ]
    }

    static let places: [String: (city: String, country: String, latitude: Double, longitude: Double)] = [
        "192.0.2.1": ("Austin", "United States", 30.27, -97.74),
        "198.51.100.7": ("Dallas", "United States", 32.78, -96.80),
        "203.0.113.10": ("Chicago", "United States", 41.88, -87.63),
        "203.0.113.9": ("Chicago", "United States", 41.88, -87.63)
    ]

    final class FakeTraceroute: TracerouteServiceProtocol {
        private let noRoute = NoRouteTraceroute()

        func trace(host: String, maxHops: Int?, timeout: TimeInterval?) async -> AsyncStream<TraceEvent> {
            if host.hasPrefix("noroute") { return await noRoute.trace(host: host, maxHops: maxHops, timeout: timeout) }
            return AsyncStream { continuation in
                var hops = UITestGeoTrace.hops
                if host.hasPrefix("late") {
                    hops[2] = TracerouteHop(hopNumber: 3, ipAddress: "203.0.113.10", times: [31.0])
                }
                // The second hop never answers.
                if host.hasPrefix("silent") {
                    hops[1] = TracerouteHop(hopNumber: 2, isTimeout: true)
                }
                // Routers up to Max Hops (#1170).
                let limit = maxHops ?? 30
                if host.hasPrefix("limit") {
                    hops = (1 ... limit).map { TracerouteHop(hopNumber: $0, ipAddress: "192.0.2.\($0)", times: [400]) }
                }
                for hop in host.hasPrefix("hold") ? [TracerouteHop(hopNumber: 1, ipAddress: "192.0.2.66")] : hops {
                    continuation.yield(.hop(hop))
                }
                // A "hold" host stays running until it is stopped, so a UI test can stop it (#751).
                if host.hasPrefix("hold") { return }
                continuation.yield(.ended(host.hasPrefix("limit") ? .hopLimit(limit) : .target))
                continuation.finish()
            }
        }

        func traceRemotely(host: String, maxHops: Int) async -> RemoteTrace {
            await noRoute.traceRemotely(host: host, maxHops: maxHops)
        }

        func stop() async {}
    }

    final class FakeGeoLocation: GeoLocationServiceProtocol {
        let delay: Duration

        init(delay: Duration = UITestGeoTrace.placeDelay) {
            self.delay = delay
        }

        func lookup(ip: String) async throws -> GeoLocation {
            try await Task.sleep(for: ip == "203.0.113.10" ? .seconds(30) : delay)
            guard let place = UITestGeoTrace.places[ip] else { throw GeoLocationError.lookupFailed("No place for \(ip)") }
            return GeoLocation(
                ip: ip, country: place.country, countryCode: "US", region: "", city: place.city,
                latitude: place.latitude, longitude: place.longitude, isp: nil
            )
        }
    }
}
