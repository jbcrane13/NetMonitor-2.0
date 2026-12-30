import Foundation

/// Where an IP address is. No location provider is in use, so nothing is ever sent and every lookup
/// throws (#1083). The initializer and `lookup(ip:)` stay as they were for a later provider.
public actor GeoLocationService: GeoLocationServiceProtocol {

    public init(session _: URLSession = .shared) {}

    public func lookup(ip: String) async throws -> GeoLocation {
        let cleanIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NetworkUtilities.isGlobalAddress(cleanIP) == true else { throw GeoLocationError.notPublic }
        throw GeoLocationError.unavailable
    }
}

// MARK: - Errors

public enum GeoLocationError: Error, LocalizedError {
    case lookupFailed(String)
    case httpError
    /// The address isn't on the public internet, so it has no place on a map.
    case notPublic
    /// The app has no location provider, so nothing was asked (#1083).
    case unavailable

    public var errorDescription: String? {
        switch self {
        case .lookupFailed(let msg): return "Geolocation lookup failed: \(msg)"
        case .httpError: return "HTTP error from geolocation service"
        case .notPublic: return "This address isn't on the public internet, so it has no location"
        case .unavailable: return "Location lookup isn't available"
        }
    }
}
