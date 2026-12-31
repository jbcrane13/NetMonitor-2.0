import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore

/// Traceroute asks before it uses check-host.net (#811, #750, #752). Every request goes to a stub.
extension CheckHostTracerouteTests {
    private static let silence: TracerouteService.Probe = { _, _, _ in ICMPResponse(kind: .timeout, sourceIP: nil, rtt: 0) }

    private static func asking(
        _ stub: StubCheckHost, probe: @escaping TracerouteService.Probe = echo, standing: @escaping TracerouteService.Standing = { _ in .elsewhere },
        tcp: @escaping TracerouteService.TCPProbe = { _ in .timeout }, resolve: @escaping TracerouteService.Resolve = { _ in ["8.8.4.9"] },
        generation: JoinGeneration = JoinGeneration(), localAtStart: @escaping TracerouteService.LocalAtStart = { { _ in false } }
    ) -> TracerouteService {
        TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)), probe: probe, linkStanding: standing,
            tcpProbe: tcp, nameOf: { _ in nil }, resolve: resolve, generation: generation, localAtStart: localAtStart
        )
    }

    private static func name(_ answer: RemoteTrace) -> String {
        switch answer {
        case .route: "route"
        case .notSent: "not sent"
        case .noAddress: "no address"
        case .failed: "failed"
        }
    }

    @Test("a trace sends nothing; it says the route is unknown and offers to ask",
          arguments: ["echo", "no socket", "silence", "retry echo"], ["wifi", "site", "mesh"])
    func nothingBeforeTheTap(path: String, link: String) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let probe = switch path {
        case "echo": Self.echo
        case "no socket": Self.noSocket
        case "silence": Self.silence
        default: Self.lostThenEcho()
        }
        let evidence = Link.evidence(from: link == "wifi" ? Link.wifi : link == "site" ? Link.siteTunnel : Link.meshTunnel)
        // Without a socket, the target misses the first two TCP connections.
        let tcp = Mutex<[TCPProbeResult]>([.connected(24), .timeout, .timeout])
        let service = Self.asking(stub, probe: probe, standing: evidence.standing(of:), tcp: { _ in tcp.withLock { $0.popLast() ?? .error } })
        let report = await Self.report(service, "files.example")

        #expect(stub.requests.isEmpty)
        #expect(report.rows.isEmpty)
        #expect(report.texts.first == "This device couldn't trace the route.")
        #expect(report.texts.contains { $0.contains("reachable") } == (path != "silence"))
        #expect(report.offer?.hasSuffix(": files.example") == true)
        #expect(report.summary == "Route unknown")
    }

    @Test("a router that answers only the first probe is hop 1, and there is no button", arguments: [1, 4])
    func theFirstReplyCounts(answers: Int) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let probes = Mutex(0)
        let report = await Self.report(Self.asking(stub, probe: { _, _, _ in
            let count = probes.withLock { count in count += 1
            return count
            }
            guard count <= answers else { return ICMPResponse(kind: .timeout, sourceIP: nil, rtt: 0) }
            return ICMPResponse(kind: .timeExceeded(routerIP: "192.0.2.1", originalSequence: 1), sourceIP: "192.0.2.1", rtt: Double(count))
        }), "files.example")

        #expect(report.rows.map(\.ipAddress) == ["192.0.2.1"])
        // When it answers again, the row holds those times, as on any other hop.
        #expect(report.rows.first?.times == (answers == 1 ? [1] : [2, 3, 4]))
        #expect(report.texts == ["No reply after hop 1", Self.stopped])
        #expect(report.offer == nil)
    }

    @Test("one request names the host, and the place comes with the route")
    func oneRequestAfterTheTap() async {
        let stub = StubCheckHost { poll in poll < 3 ? Self.pending : Self.oneHop }
        let counter = JoinGeneration()
        let service = Self.asking(stub, generation: counter)
        var report = await Self.report(service, "files.example")
        counter.advance() // A network change since the trace doesn't stop the tap: it checks the network the device is on now.
        let asks = [report.startAsking(), report.startAsking()]
        #expect(asks == [true, false])
        await report.take(service.traceRemotely(host: "files.example", maxHops: 3))

        #expect(stub.requests.filter { $0.contains("files.example") }.count == 1)
        #expect(stub.requests.filter { $0.contains("/check-traceroute") }.count == 1)
        #expect(report.origin == "Traced by check-host.net from Tehran, Iran, not from this device.")
        #expect(report.summary == "1 hop from Tehran, Iran")
        #expect(report.offer == nil)
    }

    /// Each change happens within the tap's own steps, so the tap is made directly.
    @Test("a target that was local at any moment of the tap is not sent", arguments: [
        "standing first", "standing last", "held at start", "held at the request", "counted during the lookup", "counted at the request",
        "private address", "later private address"
    ])
    func localAtTheTap(when: String) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let counter = JoinGeneration(), readings = Mutex(0), networks = Mutex(0)
        let service = Self.asking(stub, standing: { _ in
            let reading = readings.withLock { count in count += 1
            return count
            }
            if when == "standing first", reading == 1 { return .possiblyLocal }
            if when == "standing last", reading == 2 { return .possiblyLocal }
            if when == "counted at the request", reading == 2 { counter.advance() }
            return .elsewhere
        }, resolve: { _ in
            if when == "counted during the lookup" { counter.advance() }
            return switch when {
            case "private address": ["10.0.0.5"]
            case "later private address": ["8.8.4.9", "10.0.0.5"]
            default: ["8.8.4.9", "1.1.1.1"]
            }
        }, generation: counter, localAtStart: {
            let read = networks.withLock { count in count += 1
            return count
            }
            return { $0 == "1.1.1.1" && (when == "held at start" && read == 1 || when == "held at the request" && read == 3) }
        })

        #expect(await Self.name(service.traceRemotely(host: "files.example", maxHops: 3)) == "not sent")
        #expect(stub.requests.isEmpty)
    }

    @Test("a network change after the request went out is not called 'not sent'")
    func changeAfterTheRequest() async {
        let counter = JoinGeneration()
        let stub = StubCheckHost { _ in
            counter.advance()
            return "{}"
        }
        let service = Self.asking(stub, generation: counter)
        #expect(await Self.name(service.traceRemotely(host: "files.example", maxHops: 3)) == "failed")
        #expect(!stub.requests.isEmpty)
    }

    @Test("a name that can't be looked up at the tap sends nothing and keeps the button")
    func noAddressAtTheTap() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let lookups = Mutex(0)
        let service = Self.asking(stub, resolve: { _ in lookups.withLock { count in count += 1
            return count
        } == 1 ? ["8.8.4.9"] : [] })
        var report = await Self.report(service, "files.example")
        _ = report.startAsking()
        await report.take(service.traceRemotely(host: "files.example", maxHops: 3))
        #expect(stub.requests.isEmpty)
        #expect(report.offer != nil)
        #expect(report.texts.last == "Nothing was sent. The name couldn't be looked up.")
    }

    @Test("silent rows at the end are one line once the trace has ended, and stay when it was stopped")
    func silentEnd() {
        var report = TraceReport(host: "files.example")
        report.add(.hop(TracerouteHop(hopNumber: 1, ipAddress: "192.0.2.1", times: [2])))
        for hop in 2 ... 5 { report.add(.hop(TracerouteHop(hopNumber: hop, isTimeout: true))) }
        #expect(report.rows.count == 5 && report.texts.isEmpty)
        report.end()
        #expect(report.rows.count == 1 && report.texts == ["No reply after hop 1"] && report.summary == "5 hops")
    }

    private static let stopped = "Stopped at Max Hops (3) before the target answered."

    @Test("only the target's own answer marks it; when Max Hops ended the trace, the page says so (#1170)", arguments: [
        (target: 1, silent: [], texts: []), (2, [], []), (3, [], []), (4, [], [stopped]), (4, [2, 3], ["No reply after hop 1", stopped]),
        (4, [1, 2, 3], ["This device couldn't trace the route.", stopped])
    ] as [(Int, [Int32], [String])])
    func howATraceEnds(target: Int, silent: [Int32], texts: [String]) async {
        let report = await Self.report(Self.asking(StubCheckHost { _ in Self.oneHop }, probe: { ip, ttl, _ in
            if silent.contains(ttl) { return ICMPResponse(kind: .timeout, sourceIP: nil, rtt: 0) }
            if ttl >= target { return ICMPResponse(kind: .echoReply(sequence: 1), sourceIP: ip, rtt: 9) }
            return ICMPResponse(kind: .timeExceeded(routerIP: "192.0.2.\(ttl)", originalSequence: 1), sourceIP: "192.0.2.\(ttl)", rtt: 5)
        }, standing: { _ in target == 1 ? .onLink : .elsewhere }), "files.example")

        #expect(report.hops.count == (silent.count == 3 ? 0 : min(target, 3)))
        #expect((report.offer != nil) == (silent.count == 3))
        #expect(report.targetID == (target <= 3 ? report.hops.last?.id : nil))
        #expect(report.texts == texts)
    }

    @Test("a last hop with the host's own name is the target, whatever its case or a dot at the end (#1170)", arguments: [
        ("www.example.com", "www.example.com", true), ("WWW.Example.com", "www.example.com.", true),
        ("www.example.com.", "WWW.example.com", true), ("example.com", "www.example.com", false)
    ])
    func theTargetByName(host: String, last: String, isTarget: Bool) async {
        let stub = StubCheckHost { _ in Self.oneHop.replacing("8.8.4.1", with: last) }
        var report = TraceReport(host: host)
        await report.take(Self.asking(stub).traceRemotely(host: host, maxHops: 3))
        #expect(report.hops.map(\.hostname) == [last])
        #expect(report.targetID == (isTarget ? report.hops.last?.id : nil))
        #expect(stub.requests.first?.contains("host=\(host)&") == true, "the server is asked for what was typed")
    }

    /// The server's route has five hops, 8.8.4.1 to 8.8.4.5.
    @Test("another server's route ends at the target only at the host's own address, and what Max Hops left out is named", arguments: [
        (maxHops: 5, address: "8.8.4.5", silent: 0, text: nil), (5, "8.8.4.9", 0, nil),
        (3, "8.8.4.5", 0, "Hops after 3 aren't shown (Max Hops)."),
        (3, "8.8.4.5", 4, "check-host.net got no reply up to hop 3. Raise Max Hops to see its route.")
    ] as [(Int, String, Int, String?)])
    func howARemoteRouteEnds(maxHops: Int, address: String, silent: Int, text: String?) async {
        let hops = (1 ... 5).map { $0 > silent ? #"[{"host":"8.8.4.\#($0)","query_times":["1.5"]}]"# : "[{}]" }.joined(separator: ",")
        let service = Self.asking(StubCheckHost { _ in #"{"ir1.node.check-host.net":[["# + hops + "]]}" }, resolve: { _ in [address] })
        var report = await Self.report(service, "files.example")
        _ = report.startAsking()
        await report.take(service.traceRemotely(host: "files.example", maxHops: maxHops))

        let isTarget = maxHops == 5 && address == "8.8.4.5"
        #expect(report.hops.count == (silent == 0 ? maxHops : 0))
        #expect(report.targetID == (isTarget ? report.hops.last?.id : nil))
        #expect(report.texts.last == text)
        #expect((report.offer != nil) == (silent > 0), "with nothing to show, the button stays")
    }
}
