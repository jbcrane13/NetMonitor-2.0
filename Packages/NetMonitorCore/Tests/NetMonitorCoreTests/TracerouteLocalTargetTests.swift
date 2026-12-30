import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore

/// A local address is traced from this device and never sent to check-host.net (#726). No test here
/// touches a network: the name lookup, both kinds of probe and check-host.net are all stand-ins.
@Suite("Traceroute keeps local addresses on this device (#726)")
struct TracerouteLocalTargetTests {
    /// The first and last address of each local range.
    private static let local = [
        "10.0.0.0", "10.255.255.255", "172.16.0.0", "172.31.255.255", "192.168.0.0", "192.168.255.255",
        "127.0.0.1", "127.255.255.255", "169.254.0.0", "169.254.255.255", "100.64.0.0", "100.127.255.255"
    ]
    /// The neighbours of each local range, and public servers.
    private static let elsewhere = [
        "9.255.255.255", "11.0.0.0", "172.15.255.255", "172.32.0.0", "192.167.255.255", "192.169.0.0",
        "126.255.255.255", "128.0.0.0", "169.253.255.255", "169.255.0.0", "100.63.255.255", "100.128.0.0", "8.8.8.8", "203.0.113.7"
    ]

    /// What a trace showed, asked and probed.
    private struct Outcome {
        var hops: [TracerouteHop] = []
        var requests: [String] = []
        var probes: [String] = []
    }

    /// Traces `host`, which stands for `address`. `icmp` answers every ICMP probe; nil is a device
    /// with no ICMP socket. check-host.net refuses, and the TCP probe connects at once.
    private func trace(_ host: String, at address: String, icmp: ICMPResponse.Kind?) async -> Outcome {
        let requests = Mutex<[String]>([]), probes = Mutex<[String]>([])
        let session = MockURLProtocol.makeSession { request in
            requests.withLock { $0.append(request.url?.absoluteString ?? "") }
            throw URLError(.notConnectedToInternet)
        }
        let service = TracerouteService(
            session: session,
            resolve: { $0 == host ? address : nil },
            probe: { target, ttl, _ in
                probes.withLock { $0.append("ICMP \(target) \(ttl)") }
                return icmp.map { ICMPResponse(kind: $0, sourceIP: target, rtt: 1.5) }
            },
            tcpProbe: { target, ttl in
                probes.withLock { $0.append("TCP \(target) \(ttl)") }
                return .connected(2.5)
            }
        )
        var outcome = Outcome()
        for await hop in await service.trace(host: host, maxHops: 3, timeout: 0.1) { outcome.hops.append(hop) }
        outcome.requests = requests.withLock { $0 }
        outcome.probes = probes.withLock { $0 }
        return outcome
    }

    @Test("a local address that answers the first probe is one hop, and nobody else is asked", arguments: local)
    func aLocalAddressIsOneHop(address: String) async {
        let outcome = await trace(address, at: address, icmp: .echoReply(sequence: 1))

        #expect(outcome.requests.isEmpty)
        #expect(outcome.probes == ["ICMP \(address) 1"])
        #expect(outcome.hops.map(\.ipAddress) == [address])
        #expect(outcome.hops.map(\.times) == [[1.5]])
        #expect(outcome.hops.first?.hopNumber == 1)
        #expect(outcome.hops.first?.hostname == nil)
        #expect(outcome.hops.first?.isTimeout == false)
    }

    /// The resolved address decides, not what was typed.
    @Test("a name for a local address is traced here too", arguments: local)
    func aNameForALocalAddressIsOneHop(address: String) async {
        let outcome = await trace("router.example", at: address, icmp: .echoReply(sequence: 1))

        #expect(outcome.requests.isEmpty)
        #expect(outcome.hops.map(\.ipAddress) == [address])
        #expect(outcome.hops.map(\.hostname) == ["router.example"])
    }

    @Test("with no ICMP socket a local address is probed over TCP, and nobody else is asked", arguments: local)
    func withoutICMPALocalAddressUsesTCP(address: String) async {
        let outcome = await trace("router.example", at: address, icmp: nil)

        #expect(outcome.requests.isEmpty)
        #expect(outcome.probes.filter { $0.hasPrefix("TCP") }.allSatisfy { $0 == "TCP \(address) 1" })
        #expect(outcome.hops.map(\.ipAddress) == [address])
        #expect(outcome.hops.first?.times.isEmpty == false)
    }

    /// The first probe can go unanswered: the trace goes on by ICMP, as before.
    @Test("a silent local address is traced by ICMP, and nobody else is asked", arguments: local)
    func aSilentLocalAddressAsksNobody(address: String) async {
        let outcome = await trace(address, at: address, icmp: .timeout)

        #expect(outcome.requests.isEmpty)
        #expect(outcome.hops.map(\.isTimeout) == [true, true, true])
        #expect(outcome.probes.allSatisfy { $0.hasPrefix("ICMP") })
    }

    /// Everywhere else keeps the fallback: the control that shows a request would have been seen.
    @Test("any other address can still be traced by check-host.net", arguments: elsewhere, [true, false])
    func anotherAddressStillAsksCheckHost(address: String, hasICMP: Bool) async throws {
        let outcome = await trace("host.example", at: address, icmp: hasICMP ? .echoReply(sequence: 1) : nil)

        let request = try #require(outcome.requests.first)
        #expect(outcome.requests.count == 1)
        #expect(request.hasPrefix("https://check-host.net/check-traceroute?host=host.example"))
        #expect(outcome.hops.map(\.ipAddress) == [address])
    }
}
