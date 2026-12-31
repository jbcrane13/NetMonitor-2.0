import Foundation
import Network

/// check-host.net's traceroute: one of its nodes traces a public host and reports the
/// route. `TracerouteService` uses it when the user asks for it.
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
    /// A service that has failed this many polls is given up on.
    static let failedPollLimit = 10
    /// The longest the whole exchange may take, from the request for a trace to its result,
    /// however slowly the service answers; no single request is given longer than ``requestLimit``.
    var pollLimit: Duration = .seconds(60)
    var requestLimit: Duration = .seconds(15)

    /// What a poll of the result says.
    enum PollResult {
        /// A valid answer whose node hasn't finished.
        case pending
        case hops([TracerouteHop])
        /// Not a JSON object, such as a gateway's error page: the next poll may be answered.
        case failed
        /// Not a result and never going to be one: nothing for the node that was asked, or an
        /// unknown shape.
        case unreadable
    }

    /// Asks a check-host.net node to trace `host` and waits for its route. `host` is what
    /// the service is told, so the caller passes what was typed, not what it resolved to.
    /// - Parameters:
    ///   - maySend: asked in the task that sends the submit, with nothing between the
    ///     answer and the request: the last word on whether `host` may be named to the service.
    ///   - isRunning: asked before each poll; the wait ends when it says no.
    /// - Returns: the route and its node's place, or `nil` when the service didn't give one in which a hop answered.
    func route(
        to host: String, maySend: @escaping @Sendable () -> Bool = { true }, isRunning: @Sendable () async -> Bool
    ) async -> (hops: [TracerouteHop], place: String?)? {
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

        let clock = ContinuousClock()
        let deadline = clock.now + pollLimit
        guard await isRunning(),
              let (submitData, submitResponse) = await data(for: submitRequest, within: min(requestLimit, pollLimit), maySend: maySend),
              Self.isSuccess(submitResponse),
              let submitJSON = try? JSONSerialization.jsonObject(with: submitData) as? [String: Any],
              let requestId = submitJSON["request_id"] as? String,
              !requestId.isEmpty,
              // The nodes that were given the trace: only their answer is a result. A real
              // submit names its node (#726); one that names none is not waited for, since
              // nothing would tell a node's answer from any other key.
              let nodes = submitJSON["nodes"] as? [String: Any],
              !nodes.isEmpty,
              let pollURL = URL(string: "https://check-host.net/check-result/\(requestId)") else {
            return nil
        }
        var pollRequest = URLRequest(url: pollURL)
        pollRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        pollRequest.timeoutInterval = 15

        var failedPolls = 0
        for attempt in 0..<pollAttempts {
            if attempt > 0 {
                try? await Task.sleep(for: min(pollSpacing, deadline - clock.now))
            }
            let remaining = deadline - clock.now
            guard await isRunning(), remaining > .zero else { return nil }

            let poll = await data(for: pollRequest, within: min(requestLimit, remaining))
            switch poll.map({ Self.read($0.0, $0.1, nodes: Set(nodes.keys)) }) ?? .failed {
            case .pending:
                continue
            case .failed:
                failedPolls += 1
                guard failedPolls < Self.failedPollLimit else { return nil }
            case .hops(let hops):
                // An error or empty result reads as hops that never answered: not a route.
                guard hops.contains(where: { !$0.isTimeout }) else { return nil }
                return (hops, nodes.count == 1 ? nodes.values.first.flatMap(Self.place) : nil)
            case .unreadable:
                return nil
            }
        }
        return nil
    }

    /// One request, given up on after `limit` or when the task is cancelled, whatever the
    /// session's own timeout does. Nil when it failed or ran out of time.
    private func data(
        for request: URLRequest, within limit: Duration, maySend: @escaping @Sendable () -> Bool = { true }
    ) async -> (Data, URLResponse)? {
        let session = session
        return await withTaskGroup(of: (Data, URLResponse)?.self) { group in
            group.addTask {
                guard maySend() else { return nil }
                return try? await session.data(for: request, delegate: NoRedirects())
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next().flatMap { $0 }
            group.cancelAll()
            return first
        }
    }

    /// "Vienna, Austria" from a node's `["at", "Austria", "Vienna", …]`. It is outside text, so one short line of it at most.
    static func place(_ node: Any) -> String? {
        guard let node = node as? [Any], node.count > 2, let country = node[1] as? String, let city = node[2] as? String else { return nil }
        let parts = [city, country].map { $0.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespaces) }
        let place = parts.filter { !$0.isEmpty }.joined(separator: ", ")
        return place.isEmpty ? nil : String(place.prefix(60))
    }

    private static func isSuccess(_ response: URLResponse) -> Bool {
        (response as? HTTPURLResponse).map { (200 ..< 300).contains($0.statusCode) } ?? false
    }

    /// Reads the answer to a poll, its status included.
    private static func read(_ data: Data, _ response: URLResponse, nodes: Set<String>) -> PollResult {
        guard !isSuccess(response) else { return parseResult(data, nodes: nodes) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        // A busy or failing service says so for a moment. Any other error status with an object
        // for a body is an answer, and won't turn into a route by asking again.
        if status >= 500 || status == 429 || status == 408 { return .failed }
        guard case .failed = parseResult(data, nodes: nodes) else { return .unreadable }
        return .failed
    }

    /// Whether a check-host.net node could reach `ipv4` at all. An address that isn't global
    /// (loopback, private, link-local, carrier-NAT, …) means something only on this device's
    /// own network, so a remote node can't trace it.
    static func canReach(_ ipv4: String) -> Bool {
        NetworkUtilities.isGlobalAddress(ipv4) ?? false
    }

    /// Reads a poll of the result. The shape, from a real result (#726):
    ///
    ///     {"<node>": [[ <hop>, <hop>, … ]]}      null in place of the array while the node runs
    ///     <hop>:  [{"host": "185.105.238.193", "query_times": ["0.23", "0.35", "0.25"]}]
    ///             [{"query_times": [null, null, null]}]  or  [{}]  when nothing answered
    ///
    /// Times are milliseconds, as strings; numbers are read too.
    /// - Parameter nodes: the nodes that were given the trace; nil reads any key as a node.
    static func parseResult(_ data: Data, nodes: Set<String>? = nil) -> PollResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failed }
        // `{"error": null}` and the like say nothing of the node that was asked.
        let answers = json.filter { nodes?.contains($0.key) ?? true }
        guard !answers.isEmpty else { return .unreadable }
        // Every node still null: the answer is valid and unfinished.
        guard let node = answers.values.first(where: { !($0 is NSNull) }) else { return .pending }
        guard let rawHops = (node as? [Any])?.first as? [Any] else { return .unreadable }

        let hops = rawHops.enumerated().map { index, entry -> TracerouteHop in
            // A hop lists each address that answered; the route shows the first.
            let answers = entry as? [[String: Any]] ?? []
            // An empty or blank host is no answer: the first that names one is shown.
            func named(_ answer: [String: Any]) -> String? {
                (answer["host"] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
            }
            let answer = answers.first { named($0) != nil } ?? [:]
            let host = named(answer)
            let isAddress = host.map { IPv4Address($0) != nil } ?? false
            let times = (answer["query_times"] as? [Any] ?? []).compactMap(milliseconds)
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

    /// A round-trip time given as a string or a number. Nil for anything that can't be one:
    /// negative, not finite, or a JSON boolean (which reads as a number).
    private static func milliseconds(_ time: Any) -> Double? {
        let number = (time as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.doubleValue }
        guard let value = (time as? String).flatMap(Double.init) ?? number, value.isFinite, value >= 0 else { return nil }
        return value
    }
}
