import Foundation
import Synchronization
import Testing
@testable import NetMonitor_macOS

/// The public IP address comes from api.ipify.org and no other service is asked, so the Mac has no
/// provider name or location (#1086). Every request goes to a per-test stub.
@Suite("Public IP lookup (#1086)")
struct PublicIPLookupServiceTests {
    /// A stub that gives these answers in turn, then the last one again, and records what was asked.
    /// A 302 sends the request on to another host.
    private final class Network: Sendable {
        private let answers: Mutex<[Result<(status: Int, body: String), URLError>]>
        private let asked = Mutex<[String]>([])

        init(_ answers: Result<(status: Int, body: String), URLError>...) { self.answers = Mutex(answers) }

        var requests: [String] { asked.withLock { $0 } }

        func makeSession() -> URLSession {
            MockURLProtocol.makeSession { [self] request in
                let url = try #require(request.url)
                asked.withLock { $0.append(url.absoluteString) }
                let answer = try answers.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }.get()
                let response = try #require(HTTPURLResponse(
                    url: url, statusCode: answer.status, httpVersion: nil,
                    headerFields: answer.status == 302 ? ["Location": "https://redirected.example/ip"] : nil
                ))
                return (response, Data(answer.body.utf8))
            }
        }
    }

    /// A service with its own, empty saved settings.
    private func withService(_ network: Network, _ body: (PublicIPLookupService, UserDefaults) async throws -> Void) async throws {
        let suite = "PublicIPLookupServiceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(PublicIPLookupService(session: network.makeSession(), defaultsSuite: suite), defaults)
    }

    @Test func aLookupAsksOnlyIpifyAndSavesNothing() async throws {
        let network = Network(.success((200, "203.0.113.42\n")))
        try await withService(network) { service, defaults in
            let address = try await service.lookup()
            #expect(address == "203.0.113.42")
            #expect(network.requests == ["https://api.ipify.org"])
            #expect(!defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("netmonitor") })
        }
    }

    @Test("an answer that isn't an IPv4 address gives no address, and nobody else is asked", arguments: [
        (200, ""), (200, "<html>Sign in to this network</html>"), (200, "2001:db8::1"), (200, "::ffff:203.0.113.42"),
        (200, "203.0.113"), (200, "203.0.113.42\0<html>"), (302, "203.0.113.42"), (429, "203.0.113.42"), (500, "203.0.113.42")
    ])
    func aBadAnswerGivesNoAddress(status: Int, body: String) async throws {
        let network = Network(.success((status, body)))
        try await withService(network) { service, _ in
            await #expect(throws: PublicIPLookupError.invalidResponse) { try await service.lookup() }
            #expect(network.requests == ["https://api.ipify.org"])
        }
    }

    /// Version 2.3.0 saved the provider and the city with the address. After an update they are gone,
    /// even when that result is seconds old and the new lookup fails.
    @Test func whatAnEarlierVersionSavedIsDeletedAndNotUsed() async throws {
        let network = Network(.failure(URLError(.notConnectedToInternet)))
        try await withService(network) { service, defaults in
            let old = """
            {"info":{"publicIP":"198.51.100.7","isp":"Example ISP","city":"Boston","country":"US"},"timestamp":\(Date().timeIntervalSinceReferenceDate)}
            """
            defaults.set(Data(old.utf8), forKey: "netmonitor.isp.cache")

            await #expect(throws: URLError.self) { try await service.lookup() }

            #expect(defaults.object(forKey: "netmonitor.isp.cache") == nil)
            #expect(network.requests == ["https://api.ipify.org"])
        }
    }

    /// Starting the app is enough: no dashboard is open and no lookup is made (#1094).
    @MainActor @Test func startingTheAppDeletesWhatAnEarlierVersionSaved() {
        let defaults = UserDefaults.standard
        defaults.set(Data("old".utf8), forKey: "netmonitor.isp.cache")
        defer { defaults.removeObject(forKey: "netmonitor.isp.cache") }

        _ = NetMonitorApp()

        #expect(defaults.object(forKey: "netmonitor.isp.cache") == nil)
    }
}
