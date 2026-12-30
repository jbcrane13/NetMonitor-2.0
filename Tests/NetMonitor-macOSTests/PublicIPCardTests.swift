import AppKit
import Foundation
import NetMonitorCore
import Synchronization
import Testing
@testable import NetMonitor_macOS

/// Gives these answers in turn, then the last one again. The last one waits for `gate`, if there is one.
private final class StubPublicIP: PublicIPLookupServiceProtocol {
    private let answers: Mutex<[Result<String, URLError>]>
    private let gate: AsyncStream<Void>?

    init(_ answers: Result<String, URLError>..., gate: AsyncStream<Void>? = nil) {
        self.answers = Mutex(answers)
        self.gate = gate
    }

    func lookup() async throws -> String {
        if let gate, answers.withLock({ $0.count == 1 }) {
            for await _ in gate {}
        }
        return try answers.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }.get()
    }
}

@MainActor
struct PublicIPCardViewModelTests {
    private static let offline = URLError(.notConnectedToInternet)

    @Test func theConnectivityCardFollowsEachLookup() async {
        let service = StubPublicIP(.success("203.0.113.42"), .failure(Self.offline), .success("203.0.113.43"))
        let viewModel = ConnectivityCardViewModel(service: service, anchorPing: { _ in nil })
        #expect(viewModel.publicIP == nil)
        #expect(viewModel.dnsServers == "—")

        await viewModel.load()
        #expect(viewModel.publicIP == "203.0.113.42")
        #expect(viewModel.loadError == nil)

        // A failure takes the old address away. DNS is read on this Mac, so it stays.
        await viewModel.load()
        #expect(viewModel.publicIP == nil)
        #expect(viewModel.loadError == Self.offline.localizedDescription)
        #expect(!viewModel.dnsServers.isEmpty)
        #expect(viewModel.dnsServers != "—")

        await viewModel.load()
        #expect(viewModel.publicIP == "203.0.113.43")
        #expect(viewModel.loadError == nil)
    }

    @Test func theGatewayCardFollowsEachLookup() async {
        let viewModel = ISPCardViewModel(service: StubPublicIP(.failure(Self.offline), .success("203.0.113.42")))

        await viewModel.load()
        #expect(viewModel.publicIP == nil)
        #expect(viewModel.errorMessage == Self.offline.localizedDescription)

        await viewModel.load()
        #expect(viewModel.publicIP == "203.0.113.42")
        #expect(viewModel.errorMessage == nil)
    }

    /// By the second lookup the first address may belong to another network.
    @Test func theOldAddressGoesWhenTheNextLookupStarts() async throws {
        // One gate each: a stream can have only one reader.
        let (connectivityGate, connectivityOpener) = AsyncStream.makeStream(of: Void.self)
        let (gatewayGate, gatewayOpener) = AsyncStream.makeStream(of: Void.self)
        let connectivity = ConnectivityCardViewModel(
            service: StubPublicIP(.success("203.0.113.42"), .success("203.0.113.43"), gate: connectivityGate), anchorPing: { _ in nil }
        )
        let gateway = ISPCardViewModel(service: StubPublicIP(.success("203.0.113.42"), .success("203.0.113.43"), gate: gatewayGate))
        await connectivity.load()
        await gateway.load()
        #expect(connectivity.publicIP == "203.0.113.42")
        #expect(gateway.publicIP == "203.0.113.42")

        async let first: Void = connectivity.load()
        async let second: Void = gateway.load()
        try await HostedWindow.waitUntil("both cards drop the old address") { connectivity.publicIP == nil && gateway.publicIP == nil }

        connectivityOpener.finish()
        gatewayOpener.finish()
        _ = await (first, second)
        #expect(connectivity.publicIP == "203.0.113.43")
        #expect(gateway.publicIP == "203.0.113.43")
    }

    @Test("the app's own anchor ping gives a round-trip time for a host that answers")
    func shellAnchorPingMeasuresLoopback() async throws {
        let latency = try #require(
            await ConnectivityCardViewModel.shellAnchorPing("127.0.0.1"),
            "/sbin/ping got no reply from 127.0.0.1; it may not be able to open its socket on this host"
        )
        #expect(latency > 0 && latency < 1000)
    }

    /// They don't wait for the lookup, which hasn't ended here.
    @Test func everyAnchorGetsItsLatencyWhileTheLookupRuns() async throws {
        let (gate, opener) = AsyncStream.makeStream(of: Void.self)
        let viewModel = ConnectivityCardViewModel(service: StubPublicIP(.success("203.0.113.42"), gate: gate), anchorPing: { _ in 12.5 })
        async let load: Void = viewModel.load()
        try await HostedWindow.waitUntil("all four anchors have answered") { viewModel.anchorLatencies.count == 4 }
        #expect(viewModel.anchorLatencies == ["Google": 12.5, "Cloudflare": 12.5, "AWS": 12.5, "Apple": 12.5])
        #expect(viewModel.publicIP == nil)

        opener.finish()
        await load
        #expect(viewModel.publicIP == "203.0.113.42")
    }
}

/// The two dashboard cards as the window shows them. Nothing is sent.
@Suite("Dashboard cards without a provider (#1086)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct PublicIPCardPageTests {
    @Test(arguments: [Result<String, URLError>.success("203.0.113.42"), .failure(URLError(.notConnectedToInternet))])
    func theConnectivityCardHasNoProviderOrLocation(answer: Result<String, URLError>) async throws {
        try await withWindow { hosted in
            hosted.show(ConnectivityCard(session: nil, profileManager: nil, publicIPService: StubPublicIP(answer), anchorPing: { _ in 12 }))
            let address = try? answer.get()
            try await HostedWindow.waitUntil("the card shows the answer") {
                let hasAnswer = address.map(hosted.texts.contains) ?? (hosted.text("connectivity_label_error") != nil)
                return hasAnswer && hosted.texts.contains("12ms")
            }
            let texts = hosted.texts
            #expect(Set(["PUBLIC IP", "DNS", "IPV6", "GATEWAY"]).isSubset(of: texts))
            #expect(!texts.contains("ISP"))
            #expect(!texts.contains("LOCATION"))
        }
    }

    /// The addresses, uptime and speeds come from this Mac, so they don't wait for the lookup.
    @Test func theGatewayCardShowsItsOwnFiguresWhileTheLookupRuns() async throws {
        let (gate, opener) = AsyncStream.makeStream(of: Void.self)
        try await withWindow { hosted in
            hosted.show(ISPHealthCard(gatewayAddress: "192.0.2.1", service: StubPublicIP(.success("203.0.113.42"), gate: gate)))
            try await HostedWindow.waitUntil("the card shows the gateway") { hosted.texts.contains("192.0.2.1") }
            #expect(hosted.texts.contains("30-DAY UPTIME"))
            #expect(!hosted.texts.contains("203.0.113.42"))

            opener.finish()
            try await HostedWindow.waitUntil("the card shows the address") { hosted.texts.contains("203.0.113.42") }
            #expect(hosted.texts.contains("WAN"))
        }
    }

    private func withWindow(_ body: (HostedWindow) async throws -> Void) async throws {
        HostedWindow.readTextAsAccessibility(true)
        let hosted = HostedWindow()
        defer {
            hosted.close()
            HostedWindow.readTextAsAccessibility(false)
        }
        try await body(hosted)
    }
}
