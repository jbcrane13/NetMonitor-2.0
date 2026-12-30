import Foundation
import NetMonitorCore
import Synchronization
import Testing
@testable import NetMonitor_iOS

/// The public IP address comes from api.ipify.org and no other service is asked, so the app has no
/// provider name or location (#1086). Every request goes to a per-test stub.
@MainActor
struct PublicIPServiceContractTests {
    /// A stub that gives these answers in turn, then the last one again, and records what was asked.
    /// A 302 sends the request on to another host.
    private final class Network: Sendable {
        private let answers: Mutex<[Result<(status: Int, body: String), URLError>]>
        private let asked = Mutex<[String]>([])

        init(_ answers: Result<(status: Int, body: String), URLError>...) { self.answers = Mutex(answers) }

        var requests: [String] { asked.withLock { $0 } }

        /// Not on the main actor: the stub answers on a networking thread.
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

    private static let ipify = "https://api.ipify.org"

    @Test func aLookupAsksOnlyIpifyAndKnowsOnlyTheAddress() async {
        let network = Network(.success((200, "203.0.113.1\n")))
        let service = PublicIPService(session: network.makeSession())

        await service.fetchPublicIP()

        #expect(network.requests == [Self.ipify])
        #expect(service.ispInfo?.publicIP == "203.0.113.1")
        #expect(service.ispInfo?.ispName == nil)
        #expect(service.ispInfo?.locationText == nil)
        #expect(service.lastError == nil)
        #expect(!service.isLoading)
    }

    @Test("an answer that isn't an IPv4 address gives no address, and nobody else is asked", arguments: [
        (200, ""), (200, "<html>Sign in to this network</html>"), (200, "2001:db8::1"), (200, "203.0.113"), (200, "203.0.113.1\0<html>"),
        (302, "203.0.113.1"), (429, "203.0.113.1"), (500, "203.0.113.1")
    ])
    func aBadAnswerGivesNoAddress(status: Int, body: String) async {
        let network = Network(.success((status, body)))
        let service = PublicIPService(session: network.makeSession())

        await service.fetchPublicIP()

        #expect(network.requests == [Self.ipify])
        #expect(service.ispInfo == nil)
        #expect(service.lastError == PublicIPError.invalidResponse.errorDescription)
        #expect(!service.isLoading)
    }

    @Test func aFailedLookupTakesTheOldAddressAwayAndTheNextOneBringsItBack() async {
        let network = Network(.success((200, "203.0.113.1")), .failure(URLError(.notConnectedToInternet)), .success((200, "203.0.113.2")))
        let service = PublicIPService(session: network.makeSession())
        await service.fetchPublicIP()

        await service.fetchPublicIP(forceRefresh: true)
        #expect(service.ispInfo == nil)
        #expect(service.lastError != nil)
        #expect(!service.isLoading)

        // Not forced: with no address there is nothing to reuse.
        await service.fetchPublicIP()
        #expect(service.ispInfo?.publicIP == "203.0.113.2")
        #expect(service.lastError == nil)
        #expect(network.requests == [Self.ipify, Self.ipify, Self.ipify])
    }

    @Test func aRecentAddressIsReusedUnlessARefreshIsForced() async {
        let network = Network(.success((200, "203.0.113.1")), .success((200, "203.0.113.2")))
        let service = PublicIPService(session: network.makeSession())
        await service.fetchPublicIP()

        await service.fetchPublicIP()
        #expect(network.requests.count == 1)
        #expect(service.ispInfo?.publicIP == "203.0.113.1")

        await service.fetchPublicIP(forceRefresh: true)
        #expect(network.requests.count == 2)
        #expect(service.ispInfo?.publicIP == "203.0.113.2")
    }

    @Test(.timeLimit(.minutes(1))) func leavingTheScreenDuringALookupKeepsTheAddress() async throws {
        let requests = Mutex(0)
        let answer = DispatchSemaphore(value: 0)
        // `@Sendable` keeps the stub off the main actor: it answers on a networking thread.
        let service = PublicIPService(session: MockURLProtocol.makeSession { @Sendable request in
            // The second request gets no answer until the screen has been left.
            let number = requests.withLock { count in
                count += 1
                return count
            }
            if number == 2 {
                _ = answer.wait(timeout: .now() + 20)
            }
            let response = try HTTPURLResponse(url: #require(request.url), statusCode: 200, httpVersion: nil, headerFields: nil)
            return try (#require(response), Data("203.0.113.1".utf8))
        })
        await service.fetchPublicIP()

        let left = Task { await service.fetchPublicIP(forceRefresh: true) }
        while requests.withLock({ $0 }) < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(service.isLoading)
        left.cancel()
        await left.value
        answer.signal()

        #expect(service.ispInfo?.publicIP == "203.0.113.1")
        #expect(service.lastError == nil)
        #expect(!service.isLoading)
    }
}
