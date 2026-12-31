import Foundation
import NetMonitorCore

@MainActor
@Observable
final class PublicIPService: PublicIPServiceProtocol {
    private(set) var ispInfo: ISPInfo?
    private(set) var isLoading: Bool = false
    private(set) var lastError: String?

    private let session: URLSession
    private var lastFetch: Date?
    private var fetchedUnder: UInt64?
    private var askedUnder: UInt64?
    private let cacheDuration: TimeInterval = 300
    private let changes: JoinGeneration

    init() {
        changes = NetworkJoinClock.countingGeneration()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        // A stored answer may be another network's address.
        config.urlCache = nil
        self.session = URLSession(configuration: config)
    }

    /// Initialiser for testing — injects a custom URLSession (e.g. one configured with
    /// MockURLProtocol) so the request can be intercepted in tests.
    init(session: URLSession, changes: JoinGeneration = NetworkJoinClock.countingGeneration()) {
        self.session = session
        self.changes = changes
    }

    func fetchPublicIP(forceRefresh: Bool = false) async {
        if !forceRefresh,
           let lastFetch = lastFetch,
           Date().timeIntervalSince(lastFetch) < cacheDuration,
           changes.value == fetchedUnder,
           ispInfo != nil {
            return
        }

        isLoading = true
        lastError = nil

        defer { isLoading = false }

        let lastFetchBefore = lastFetch
        let count = changes.value
        askedUnder = count
        do {
            let info = try await ISPInfo(publicIP: fetchAddress())
            // A later lookup has begun after a network change, so this reply is the old network's (#1158).
            guard askedUnder == count else { return }
            ispInfo = info
            lastFetch = Date()
            fetchedUnder = count
        } catch {
            // Leaving the screen ends the lookup; that says nothing about the address. Nor does a failure
            // when an overlapping lookup has found one.
            guard !Task.isCancelled, lastFetch == lastFetchBefore else { return }
            ispInfo = nil
            lastError = error.localizedDescription
        }
    }

    /// Asks api.ipify.org, which has only an IPv4 address, and no other service: the provider's
    /// name and the location aren't known (#1086).
    private func fetchAddress() async throws -> String {
        guard let url = URL(string: "https://api.ipify.org") else {
            throw PublicIPError.invalidResponse
        }
        let (data, response) = try await session.data(from: url, delegate: NoRedirects())
        // A network's sign-in page can answer too, so only an IPv4 address counts.
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let address = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              ServiceUtilities.isIPv4Address(address)
        else {
            throw PublicIPError.invalidResponse
        }
        return address
    }
}

/// Legacy alias — new code should use NetworkError directly
enum PublicIPError: LocalizedError {
    case invalidResponse
    case decodingError

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "Invalid response from server"
        case .decodingError: "Could not parse response"
        }
    }

    // periphery:ignore
    var asNetworkError: NetworkError {
        switch self {
        case .invalidResponse: .invalidResponse
        case .decodingError: .invalidResponse
        }
    }
}
