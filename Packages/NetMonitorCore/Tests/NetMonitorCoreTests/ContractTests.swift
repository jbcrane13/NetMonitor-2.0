import Foundation
import Testing
@testable import NetMonitorCore

/// All URL contract tests live in one `.serialized` suite to prevent shared
/// `MockURLProtocol.requestHandler` from being overwritten by concurrent tests.
extension GlobalMockURLProtocolSuites {
    @Suite(.serialized)
    struct ContractTests {

        // MARK: - WorldPingService

        struct WorldPingServiceContractTests {

            // Resets shared handler before each test runs to prevent bleed-in from
            // a previous test if the suite is ever moved to parallel execution.
            init() { MockURLProtocol.requestHandler = nil }

            @Test("Full ping flow: real decoder parses submit response and maps 5 nodes")
            func fullPingFlowDecodesAllNodes() async throws {
                let submitJSON = try MockURLProtocol.loadFixture(named: "globalping-submit-success.json")
                let resultsJSON = try MockURLProtocol.loadFixture(named: "globalping-result-complete.json")
                let session = MockURLProtocol.makeSession { request in
                    let data = request.httpMethod == "POST" ? Data(submitJSON.utf8) : Data(resultsJSON.utf8)
                    let url = request.url ?? URL(fileURLWithPath: "/")
                    let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                    return (response, data)
                }

                let service = WorldPingService(session: session)
                var results: [WorldPingLocationResult] = []
                for await result in await service.ping(host: "google.com", maxNodes: 5) {
                    results.append(result)
                }

                #expect(results.count == 5, "All 5 nodes from fixture should be returned")
                #expect(results.allSatisfy { $0.isSuccess }, "All nodes in complete fixture should succeed")
            }

            @Test("Latency value from timings.total is used as latencyMs")
            func latencyFromTimingsTotal() async throws {
                let submitJSON = try MockURLProtocol.loadFixture(named: "globalping-submit-success.json")
                let resultsJSON = try MockURLProtocol.loadFixture(named: "globalping-result-complete.json")
                let session = MockURLProtocol.makeSession { request in
                    let data = request.httpMethod == "POST" ? Data(submitJSON.utf8) : Data(resultsJSON.utf8)
                    let url = request.url ?? URL(fileURLWithPath: "/")
                    let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                    return (response, data)
                }

                let service = WorldPingService(session: session)
                var results: [WorldPingLocationResult] = []
                for await result in await service.ping(host: "google.com", maxNodes: 5) {
                    results.append(result)
                }

                // Frankfurt node in fixture: timings.total = 32.0 ms
                let frankfurt = results.first(where: { $0.city == "Frankfurt" })
                #expect(frankfurt != nil, "Frankfurt node should be present")
                if let ms = frankfurt?.latencyMs {
                    #expect(abs(ms - 32.0) < 0.1, "timings.total=32.0 should map to 32ms, got \(ms)ms")
                }
            }

            @Test("Node metadata (city, continent name) is mapped from probe fields")
            func nodeMetadataIsPopulated() async throws {
                let submitJSON = try MockURLProtocol.loadFixture(named: "globalping-submit-success.json")
                let resultsJSON = try MockURLProtocol.loadFixture(named: "globalping-result-complete.json")
                let session = MockURLProtocol.makeSession { request in
                    let data = request.httpMethod == "POST" ? Data(submitJSON.utf8) : Data(resultsJSON.utf8)
                    let url = request.url ?? URL(fileURLWithPath: "/")
                    let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                    return (response, data)
                }

                let service = WorldPingService(session: session)
                var results: [WorldPingLocationResult] = []
                for await result in await service.ping(host: "8.8.8.8", maxNodes: 5) {
                    results.append(result)
                }

                let cityNames = results.map { $0.city }
                #expect(cityNames.contains("Frankfurt"))
                #expect(cityNames.contains("Ashburn"))
                #expect(cityNames.contains("Tokyo"))
                // Globalping uses continent codes; service maps them to continent display names
                let countries = results.map { $0.country }
                #expect(countries.contains("Europe"))
                #expect(countries.contains("North America"))
            }

            @Test("All-timeout response: nodes returned as isSuccess=false with nil latency")
            func allTimeoutNodesReturnedWithFailure() async throws {
                let submitJSON = try MockURLProtocol.loadFixture(named: "globalping-submit-success.json")
                let resultsJSON = try MockURLProtocol.loadFixture(named: "globalping-result-all-timeout.json")
                let session = MockURLProtocol.makeSession { request in
                    let data = request.httpMethod == "POST" ? Data(submitJSON.utf8) : Data(resultsJSON.utf8)
                    let url = request.url ?? URL(fileURLWithPath: "/")
                    let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                    return (response, data)
                }

                let service = WorldPingService(session: session)
                var results: [WorldPingLocationResult] = []
                for await result in await service.ping(host: "unreachable.example", maxNodes: 5) {
                    results.append(result)
                }

                #expect(results.count == 5, "All 5 nodes should still be returned even on timeout")
                #expect(results.allSatisfy { !$0.isSuccess }, "All timeout nodes should have isSuccess=false")
                #expect(results.allSatisfy { $0.latencyMs == nil }, "All timeout nodes should have nil latency")
            }

            @Test("HTTP error on submit finishes stream empty and sets lastError")
            func httpErrorOnSubmitFinishesEmptyWithLastError() async throws {
                let session = MockURLProtocol.makeSession { request in
                    let response = try #require(HTTPURLResponse(
                        url: request.url ?? URL(string: "https://example.com")!,
                        statusCode: 500,
                        httpVersion: nil,
                        headerFields: ["Content-Type": "application/json"]
                    ))
                    return (response, Data("{\"error\": \"internal server error\"}".utf8))
                }

                let service = WorldPingService(session: session)
                var results: [WorldPingLocationResult] = []
                for await result in await service.ping(host: "google.com", maxNodes: 5) {
                    results.append(result)
                }

                #expect(results.isEmpty, "HTTP error should NOT yield a fake result — stream finishes empty so ViewModel sets errorMessage")
                #expect(service.lastError != nil, "lastError should be set with the error description")
                #expect(service.lastError?.isEmpty == false, "lastError should contain a meaningful message")
            }

            @Test("Network error on submit finishes stream empty and sets lastError")
            func networkErrorOnSubmitFinishesEmptyWithLastError() async throws {
                let session = MockURLProtocol.makeSession { _ in
                    throw URLError(.notConnectedToInternet)
                }

                let service = WorldPingService(session: session)
                var results: [WorldPingLocationResult] = []
                for await result in await service.ping(host: "google.com", maxNodes: 5) {
                    results.append(result)
                }

                #expect(results.isEmpty, "Network error should NOT yield a fake result — stream finishes empty")
                #expect(service.lastError != nil, "lastError should be set on network failure")
            }

            @Test("Results are sorted by ascending latency")
            func resultsAreSortedByLatency() async throws {
                let submitJSON = try MockURLProtocol.loadFixture(named: "globalping-submit-success.json")
                let resultsJSON = try MockURLProtocol.loadFixture(named: "globalping-result-complete.json")
                let session = MockURLProtocol.makeSession { request in
                    let data = request.httpMethod == "POST" ? Data(submitJSON.utf8) : Data(resultsJSON.utf8)
                    let url = request.url ?? URL(fileURLWithPath: "/")
                    let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                    return (response, data)
                }

                let service = WorldPingService(session: session)
                var results: [WorldPingLocationResult] = []
                for await result in await service.ping(host: "test.com", maxNodes: 5) {
                    results.append(result)
                }

                let latencies = results.compactMap { $0.latencyMs }
                #expect(latencies == latencies.sorted(), "Results should be sorted by ascending latency: \(latencies)")
            }
        }
    }
}
