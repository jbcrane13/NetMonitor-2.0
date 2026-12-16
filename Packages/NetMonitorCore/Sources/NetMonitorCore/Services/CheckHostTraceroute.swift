import Foundation
import Network

/// check-host.net's traceroute: one of its nodes traces a public host and reports the
/// route. `TracerouteService` uses it when this device can't trace by itself.
///
/// API flow:
/// 1. GET https://check-host.net/check-traceroute?host=HOST&max_nodes=1  →  request_id
/// 2. Poll GET https://check-host.net/check-result/REQUEST_ID until the result is ready
struct CheckHostTraceroute: Sendable {
    var session: URLSession = .shared

    /// How many times the result is asked for, ``pollSpacing`` apart: 46 s in all. A real
    /// result took 27 s to be ready (#726).
    var pollAttempts = 24
    var pollSpacing: Duration = .seconds(2)

    /// What a poll of the result says.
    enum PollResult {
        /// A valid answer whose node hasn't finished.
        case pending
        case hops([TracerouteHop])
        /// Not a result and never going to be one: not JSON, not an object, or an unknown shape.
        case unreadable
    }

    /// Asks a check-host.net node to trace `host` and waits for its route.
    /// - Parameter isRunning: asked before each poll; the wait ends when it says no.
    /// - Returns: the route, or `nil` when the service didn't give one in which a hop answered.
    func hops(to host: String, isRunning: @Sendable () async -> Bool) async -> [TracerouteHop]? {
        guard var components = URLComponents(string: "https://check-host.net/check-traceroute") else {
            return nil
        }
        components.queryItems = [
            URLQueryItem(name: "host", value: host),
            URLQueryItem(name: "max_nodes", value: "1")
        ]
        guard let submitURL = components.url else { return nil }

        var submitRequest = URLRequest(url: submitURL)
        submitRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        submitRequest.setValue("NetMonitor/2.0", forHTTPHeaderField: "User-Agent")
        submitRequest.timeoutInterval = 15

        guard await isRunning(),
              let (submitData, submitResponse) = try? await session.data(for: submitRequest),
              Self.isSuccess(submitResponse),
              let submitJSON = try? JSONSerialization.jsonObject(with: submitData) as? [String: Any],
              let requestId = submitJSON["request_id"] as? String,
              !requestId.isEmpty,
              let pollURL = URL(string: "https://check-host.net/check-result/\(requestId)") else {
            return nil
        }
        var pollRequest = URLRequest(url: pollURL)
        pollRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        pollRequest.timeoutInterval = 15

        for attempt in 0..<pollAttempts {
            if attempt > 0 {
                try? await Task.sleep(for: pollSpacing)
            }
            guard await isRunning() else { return nil }

            guard let (pollData, pollResponse) = try? await session.data(for: pollRequest) else { continue }
            // An error status won't turn into a route by asking again.
            guard Self.isSuccess(pollResponse) else { return nil }
            switch Self.parseResult(pollData) {
            case .pending:
                continue
            case .hops(let hops):
                // An error or empty result reads as hops that never answered: not a route.
                return hops.contains { !$0.isTimeout } ? hops : nil
            case .unreadable:
                return nil
            }
        }
        return nil
    }

    private static func isSuccess(_ response: URLResponse) -> Bool {
        (response as? HTTPURLResponse).map { (200 ..< 300).contains($0.statusCode) } ?? false
    }

    /// Whether a check-host.net node could reach `ipv4` at all. An address that isn't global
    /// (loopback, private, link-local, carrier-NAT, …) means something only on this device's
    /// own network, so a remote node can't trace it.
    static func canReach(_ ipv4: String) -> Bool {
        NetworkUtilities.isGlobalAddress(ipv4) ?? true
    }

    /// Reads a poll of the result. The shape, from a real result (#726):
    ///
    ///     {"<node>": [[ <hop>, <hop>, … ]]}      null in place of the array while the node runs
    ///     <hop>:  [{"host": "185.105.238.193", "query_times": ["0.23", "0.35", "0.25"]}]
    ///             [{"query_times": [null, null, null]}]  or  [{}]  when nothing answered
    ///
    /// Times are milliseconds, as strings; numbers are read too.
    static func parseResult(_ data: Data) -> PollResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], !json.isEmpty else { return .unreadable }
        // Every node still null: the answer is valid and unfinished.
        guard let node = json.values.first(where: { !($0 is NSNull) }) else { return .pending }
        guard let rawHops = (node as? [Any])?.first as? [Any] else { return .unreadable }

        let hops = rawHops.enumerated().map { index, entry -> TracerouteHop in
            // A hop lists each address that answered; the route shows the first.
            let answers = entry as? [[String: Any]] ?? []
            let answer = answers.first { $0["host"] is String } ?? [:]
            let host = answer["host"] as? String
            let isAddress = host.map { IPv4Address($0) != nil } ?? false
            let times = (answer["query_times"] as? [Any] ?? []).compactMap { time in
                (time as? String).flatMap(Double.init) ?? (time as? NSNumber)?.doubleValue
            }
            return TracerouteHop(
                hopNumber: index + 1,
                ipAddress: isAddress ? host : nil,
                hostname: isAddress ? nil : host,
                times: times,
                isTimeout: host == nil
            )
        }
        return .hops(hops)
    }
}
