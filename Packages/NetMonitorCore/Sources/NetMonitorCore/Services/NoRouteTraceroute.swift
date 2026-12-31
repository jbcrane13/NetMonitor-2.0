import Foundation
import Synchronization

/// For the apps' Traceroute UI tests (#811): no trace finds a route, and nothing is ever sent. Another server
/// "may be asked", but not about a host starting "noroute-local".
public final class NoRouteTraceroute: TracerouteServiceProtocol {
    private let timesAsked = Atomic(0)

    public init() {}

    public func trace(host: String, maxHops: Int?, timeout: TimeInterval?) async -> AsyncStream<TraceEvent> {
        AsyncStream { continuation in
            continuation.yield(.routeUnknown(responseTime: 12, canAskRemote: !host.hasPrefix("noroute-local")))
            continuation.finish()
        }
    }

    /// The last row is the host this was asked about, and its time how often it was asked.
    public func traceRemotely(host: String, maxHops: Int) async -> RemoteTrace {
        let count = timesAsked.add(1, ordering: .relaxed).newValue
        return .route([
            TracerouteHop(hopNumber: 1, ipAddress: "198.51.100.7", times: [18.4]),
            TracerouteHop(hopNumber: 2, ipAddress: "203.0.113.9", hostname: host, times: [Double(count)])
        ], place: "Vienna, Austria", end: .target)
    }

    public func stop() async {}
}
