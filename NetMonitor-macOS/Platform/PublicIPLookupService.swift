import Foundation
import NetMonitorCore

protocol PublicIPLookupServiceProtocol: Sendable {
    func lookup() async throws -> String
}

/// This Mac's public IPv4 address, from api.ipify.org. No other service is asked, so the internet
/// provider's name and the location aren't known (#1086). The answer isn't saved: it may be wrong
/// as soon as the Mac changes networks.
actor PublicIPLookupService: PublicIPLookupServiceProtocol {
    /// Where earlier versions saved the address with the provider's name and the city.
    static let oldSavedKey = "netmonitor.isp.cache"

    /// Gives up after ten seconds in all, and never reuses an answer.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private let session: URLSession
    private let defaults: UserDefaults

    init(session: URLSession? = nil, defaultsSuite: String? = nil) {
        self.session = session ?? Self.session
        defaults = defaultsSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    /// Deletes what earlier versions saved. The app does this at every launch, so it goes even if no
    /// dashboard is opened (#1094).
    static func deleteOldSavedAnswer(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: oldSavedKey)
    }

    func lookup() async throws -> String {
        Self.deleteOldSavedAnswer(in: defaults)
        guard let url = URL(string: "https://api.ipify.org") else { throw PublicIPLookupError.invalidResponse }
        let (data, response) = try await session.data(from: url, delegate: NoRedirects())
        // A network's sign-in page can answer too, so only an IPv4 address counts.
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let address = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              ServiceUtilities.isIPv4Address(address)
        else {
            throw PublicIPLookupError.invalidResponse
        }
        return address
    }
}

enum PublicIPLookupError: LocalizedError {
    case invalidResponse

    var errorDescription: String? {
        "Couldn't read the public IP address."
    }
}
