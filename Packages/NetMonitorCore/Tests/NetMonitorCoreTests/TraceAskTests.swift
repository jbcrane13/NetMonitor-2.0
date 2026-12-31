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
        #expect(report.texts == ["No reply after hop 1"])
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
}
