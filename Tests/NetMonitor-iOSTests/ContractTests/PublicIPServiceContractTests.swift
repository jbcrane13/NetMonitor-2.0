import Foundation
import NetMonitorCore
import Synchronization
import Testing
@testable import NetMonitor_iOS

/// The public IP address comes from api.ipify.org and no other service is asked, so the app has no
/// provider name or location (#1086). Every request goes to a per-test stub.
@Suite(.serialized) @MainActor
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

    /// The dashboards share one service, so two lookups can overlap. One of them fails, the other finds the address.
    @Test(.timeLimit(.minutes(1)), arguments: [1, 2])
    func aFailedLookupKeepsTheAddressAnOverlappingOneFound(failing: Int) async throws {
        let service = PublicIPService(session: HoldsTheFirstRequest.session(failing: failing))

        let older = Task { await service.fetchPublicIP() }
        try await HoldsTheFirstRequest.wait(for: 1)
        await service.fetchPublicIP()
        #expect(service.ispInfo?.publicIP == (failing == 1 ? "203.0.113.2" : nil))
        HoldsTheFirstRequest.end(1)
        await older.value

        #expect(service.ispInfo?.publicIP == (failing == 1 ? "203.0.113.2" : "203.0.113.1"))
    }

    /// A counter past its first path, so each later update is a move.
    private static func counter() -> JoinGeneration {
        let changes = JoinGeneration()
        changes.notePathUpdate()
        return changes
    }

    /// #1158: lookup 1 starts, the device moves, then lookup 2 starts.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aReplyFromBeforeAMoveIsNotPublished(firstAnswersFirst: Bool) async throws {
        let changes = Self.counter()
        let session = HoldsTheFirstRequest.session(holding: firstAnswersFirst ? 2 : 1, failing: firstAnswersFirst ? 2 : 0)
        let service = PublicIPService(session: session, changes: changes)
        let older = Task { await service.fetchPublicIP() }
        try await HoldsTheFirstRequest.wait(for: 1)
        changes.notePathUpdate()
        let newer = Task { await service.fetchPublicIP() }
        if firstAnswersFirst { try await HoldsTheFirstRequest.wait(for: 2) } else { await newer.value }
        HoldsTheFirstRequest.end(1)
        await older.value
        HoldsTheFirstRequest.end(2)
        await newer.value
        #expect(service.ispInfo?.publicIP == (firstAnswersFirst ? nil : "203.0.113.2"))
    }

    /// With no later lookup the result still counts: a path update isn't always a move, and a failure clears the old address.
    @Test(.timeLimit(.minutes(1)), arguments: [0, 2])
    func aPathUpdateDuringALoneLookupChangesNothing(failing: Int) async throws {
        let changes = Self.counter()
        let service = PublicIPService(session: HoldsTheFirstRequest.session(holding: 2, failing: failing), changes: changes)
        for number in [1, 2] {
            let lookup = Task { await service.fetchPublicIP(forceRefresh: true) }
            try await HoldsTheFirstRequest.wait(for: number)
            if number == 2 { changes.notePathUpdate() }
            HoldsTheFirstRequest.end(number)
            await lookup.value
        }
        #expect(service.ispInfo?.publicIP == (failing == 0 ? "203.0.113.2" : nil))
    }

    @Test func aRecentAddressIsNotReusedAfterAMove() async {
        let changes = Self.counter()
        let network = Network(.success((200, "203.0.113.1")), .success((200, "203.0.113.2")))
        let service = PublicIPService(session: network.makeSession(), changes: changes)
        await service.fetchPublicIP()
        changes.notePathUpdate()
        await service.fetchPublicIP()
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

/// Holds the first requests until told to end them, and ends later ones at once. It must not block: every stub
/// loads on one thread. `session` sets the state, so the tests using it run one at a time.
private final class HoldsTheFirstRequest: URLProtocol, @unchecked Sendable {
    static let state = Mutex<(held: [(request: HoldsTheFirstRequest, thread: Thread)], holding: Int, failing: Int)>(([], 1, 0))
    private var number = 0

    static func session(holding: Int = 1, failing: Int) -> URLSession {
        state.withLock { $0 = ([], holding, failing) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HoldsTheFirstRequest.self]
        return URLSession(configuration: configuration)
    }

    static func wait(for count: Int) async throws {
        while state.withLock({ $0.held.count < count }) {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let thread = Thread.current
        let isHeld = Self.state.withLock { state in
            number = state.held.count + 1
            guard state.held.count < state.holding else { return false }
            state.held.append((self, thread))
            return true
        }
        if !isHeld { finish() }
    }

    /// Ends the held request of that number; nothing if it wasn't held.
    static func end(_ number: Int) {
        state.withLock { state in
            guard number <= state.held.count else { return }
            let held = state.held[number - 1]
            held.request.perform(#selector(finish), on: held.thread, with: nil, waitUntilDone: false)
        }
    }

    @objc private func finish() {
        guard number != Self.state.withLock({ $0.failing }), let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("203.0.113.\(number)".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
