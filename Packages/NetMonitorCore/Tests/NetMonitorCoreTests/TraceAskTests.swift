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

    private static func report(_ service: TracerouteService, _ host: String = "files.example") async -> TraceReport {
        var report = TraceReport(host: host)
        for await event in await service.trace(host: host, maxHops: 3, timeout: 0.1) { report.add(event) }
        report.end()
        return report
    }

    private static func name(_ answer: RemoteTrace) -> String {
        switch answer {
        case .route: "route"
        case .notSent: "not sent"
        case .failed: "failed"
        }
    }

    @Test("SKETCH a trace sends nothing; it says the route is unknown and offers to ask", arguments: ["echo", "no socket", "silence", "retry echo"], ["wifi", "site", "mesh"])
    func nothingBeforeTheTap(path: String, link: String) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let probe = switch path {
        case "echo": Self.echo
        case "no socket": Self.noSocket
        case "silence": Self.silence
        default: Self.lostThenEcho()
        }
        let evidence = Link.evidence(from: link == "wifi" ? Link.wifi : link == "site" ? Link.siteTunnel : Link.meshTunnel)
        let service = Self.asking(stub, probe: probe, standing: evidence.standing(of:), tcp: { _ in .connected(24) })
        let report = await Self.report(service)

        #expect(stub.requests.isEmpty)
        #expect(report.rows.isEmpty)
        #expect(report.texts.first == "This device couldn't trace the route.")
        #expect(report.texts.contains { $0.contains("reachable") } == (path != "silence"))
        #expect(report.offer?.hasSuffix(": files.example") == true)
        #expect(report.summary == "Route unknown")
    }

    @Test("SKETCH one request names the host, and the place comes with the route")
    func oneRequestAfterTheTap() async {
        let stub = StubCheckHost { poll in poll < 3 ? Self.pending : Self.oneHop }
        let service = Self.asking(stub)
        var report = await Self.report(service)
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
    @Test("SKETCH a target that was local at any moment of the tap is not sent", arguments: [
        "standing first", "standing last", "held at start", "held at the request", "counted during the lookup", "private address", "later private address"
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

    @Test("SKETCH a network change after the request went out is not called 'not sent'")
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

    @Test("SKETCH a name that can't be looked up at the tap sends nothing and keeps the button")
    func noAddressAtTheTap() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let lookups = Mutex(0)
        let service = Self.asking(stub, resolve: { _ in lookups.withLock { count in count += 1
            return count
        } == 1 ? ["8.8.4.9"] : [] })
        var report = await Self.report(service)
        _ = report.startAsking()
        await report.take(service.traceRemotely(host: "files.example", maxHops: 3))
        #expect(stub.requests.isEmpty)
        #expect(report.offer != nil)
        #expect(report.texts.last == "check-host.net didn't return a route.")
    }

    @Test("SKETCH silent rows at the end are one line once the trace has ended, and stay when it was stopped")
    func silentEnd() {
        var report = TraceReport(host: "files.example")
        report.add(.hop(TracerouteHop(hopNumber: 1, ipAddress: "192.0.2.1", times: [2])))
        for hop in 2 ... 5 { report.add(.hop(TracerouteHop(hopNumber: hop, isTimeout: true))) }
        #expect(report.rows.count == 5 && report.texts.isEmpty)
        report.end()
        #expect(report.rows.count == 1 && report.texts == ["No reply after hop 1"] && report.hops.count == 5)
    }
}
