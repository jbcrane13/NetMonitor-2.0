import Testing
import Foundation
import NetMonitorCore
@testable import NetMonitor_iOS

/// PublicIPService's error texts and first state. `PublicIPServiceContractTests` covers its request
/// and every answer to it.

@MainActor
struct PublicIPServiceTests {

    // MARK: - PublicIPError

    @Test("PublicIPError.invalidResponse has descriptive error message")
    func invalidResponseErrorDescription() {
        let error = PublicIPError.invalidResponse
        #expect(error.errorDescription == "Invalid response from server")
    }

    @Test("PublicIPError.decodingError has descriptive error message")
    func decodingErrorDescription() {
        let error = PublicIPError.decodingError
        #expect(error.errorDescription == "Could not parse response")
    }

    @Test("PublicIPError.asNetworkError maps invalidResponse correctly")
    func invalidResponseMapsToNetworkError() {
        let error = PublicIPError.invalidResponse
        #expect(error.asNetworkError.errorDescription == NetworkError.invalidResponse.errorDescription)
    }

    @Test("PublicIPError.asNetworkError maps decodingError to invalidResponse")
    func decodingErrorMapsToNetworkError() {
        let error = PublicIPError.decodingError
        #expect(error.asNetworkError.errorDescription == NetworkError.invalidResponse.errorDescription)
    }

    // MARK: - Initial state

    @Test("PublicIPService starts with nil ispInfo and not loading")
    func initialState() {
        let session = MockURLProtocol.makeSession { _ in throw URLError(.badURL) }
        let service = PublicIPService(session: session)
        #expect(service.ispInfo == nil)
        #expect(service.isLoading == false)
    }
}
