import Foundation

/// IP geolocation service using ip-api.com free tier.
/// NOTE: ip-api.com free tier is HTTP only. Add an NSExceptionDomains entry for
/// "ip-api.com" with NSExceptionAllowsInsecureHTTPLoads = true in your Info.plist.
/// Rate limit: 45 requests/minute on the free tier.
public actor GeoLocationService: GeoLocationServiceProtocol {

    private var cache: [String: GeoLocation] = [:]
    private let baseURL = "http://ip-api.com/json"
    private let session: URLSession
    private let networks: @Sendable () -> NetworkUtilities.LocalNetworks
    private let generation: JoinGeneration

    /// What was known of this device's network when the service was made: the trace of a
    /// lookup that names none.
    private let whenMade: GeoTraceContext

    public init(session: URLSession = .shared) {
        self.init(session: session, networks: NetworkUtilities.LocalNetworks.current, generation: NetworkJoinClock.countingGeneration())
    }

    /// Test seam: replaces the reading of this device's networks and the count of its
    /// network changes.
    init(session: URLSession, networks: @escaping @Sendable () -> NetworkUtilities.LocalNetworks, generation: JoinGeneration = JoinGeneration()) {
        self.session = session
        self.networks = networks
        self.generation = generation
        whenMade = GeoTraceContext(networks: networks(), generation: generation.value)
    }

    public func beginTrace() async -> GeoTraceContext {
        GeoTraceContext(networks: networks(), generation: generation.value)
    }

    /// Whether `address`, a hop of `trace`, may be on a network this device is on or has
    /// been on since that trace began. A network change is known from the change counter
    /// (so going away and coming back counts) and from the networks no longer being what
    /// they were. After one, every address of that trace may be: the hop could have been
    /// found on the other network. Nothing here suspends, and nothing suspends between
    /// this and the request.
    private func mayBeLocal(_ address: String, in trace: GeoTraceContext) -> Bool {
        guard let start = trace.networks else { return true }
        let current = networks()
        return trace.hasChanged(or: generation.value != trace.generation || current != start) || current.mayHold(address)
    }

    /// A lookup that belongs to no announced trace: held to the network the service was made on.
    public func lookup(ip: String) async throws -> GeoLocation {
        try await lookup(ip: ip, in: whenMade)
    }

    public func lookup(ip: String, in trace: GeoTraceContext) async throws -> GeoLocation {
        let cleanIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)

        // Only a global address is ever sent to the provider. A traced hop on this device's own
        // network (the router, a LAN device, a carrier-NAT hop, loopback) has no place on a map,
        // and its address is nobody else's business.
        guard let isGlobal = NetworkUtilities.isGlobalAddress(cleanIP) else { throw URLError(.badURL) }
        // A global address on one of this device's own networks (a LAN numbered from public
        // space, a tunnel's far end) is as local as a private one. Not knowing the networks
        // is not knowing it is remote.
        // Every hop is weighed, private ones too: that is where a change of network under
        // the trace is seen and marked, and a private hop may be the only one found there.
        let mayBeLocal = mayBeLocal(cleanIP, in: trace)
        guard isGlobal, !mayBeLocal else { throw GeoLocationError.notPublic }

        if let cached = cache[cleanIP] {
            return cached
        }

        guard let url = URL(string: "\(baseURL)/\(cleanIP)?fields=status,message,country,countryCode,region,city,lat,lon,isp") else {
            throw URLError(.badURL)
        }

        let (data, response) = try await session.data(from: url)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw GeoLocationError.httpError
        }

        let decoded = try JSONDecoder().decode(IPAPIResponse.self, from: data)

        guard decoded.status == "success" else {
            throw GeoLocationError.lookupFailed(decoded.message ?? "Unknown error")
        }

        let location = GeoLocation(
            ip: cleanIP,
            country: decoded.country,
            countryCode: decoded.countryCode,
            region: decoded.region,
            city: decoded.city,
            latitude: decoded.lat,
            longitude: decoded.lon,
            isp: decoded.isp
        )

        cache[cleanIP] = location
        return location
    }
}

// MARK: - Private Response Type

private struct IPAPIResponse: Decodable {
    let status: String
    let message: String?
    let country: String
    let countryCode: String
    let region: String
    let city: String
    let lat: Double
    let lon: Double
    let isp: String?

    private enum CodingKeys: String, CodingKey {
        case status, message, country, countryCode, region, city, lat, lon, isp
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = try container.decode(String.self, forKey: .status)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        country = (try? container.decode(String.self, forKey: .country)) ?? ""
        countryCode = (try? container.decode(String.self, forKey: .countryCode)) ?? ""
        region = (try? container.decode(String.self, forKey: .region)) ?? ""
        city = (try? container.decode(String.self, forKey: .city)) ?? ""
        lat = (try? container.decode(Double.self, forKey: .lat)) ?? 0
        lon = (try? container.decode(Double.self, forKey: .lon)) ?? 0
        isp = try? container.decode(String.self, forKey: .isp)
    }
}

// MARK: - Errors

public enum GeoLocationError: Error, LocalizedError {
    case lookupFailed(String)
    case httpError
    /// The address isn't on the public internet, so nothing was asked.
    case notPublic

    public var errorDescription: String? {
        switch self {
        case .lookupFailed(let msg): return "Geolocation lookup failed: \(msg)"
        case .httpError: return "HTTP error from geolocation service"
        case .notPublic: return "This address isn't on the public internet, so it has no location"
        }
    }
}
