import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore

/// Holds whoever passes until it is opened, and counts them.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var arrivals = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// How many have arrived, whether or not they have been let through.
    var entered: Int {
        lock.withLock { arrivals }
    }

    func pass() async {
        await withCheckedContinuation { continuation in
            let goesThrough = lock.withLock {
                arrivals += 1
                if !isOpen {
                    waiting.append(continuation)
                }
                return isOpen
            }
            if goesThrough {
                continuation.resume()
            }
        }
    }

    func open() {
        let held = lock.withLock {
            isOpen = true
            defer { waiting = [] }
            return waiting
        }
        held.forEach { $0.resume() }
    }
}

// MARK: - Round 7 (#747): incomplete evidence, a network that changes, and hops after a stop

extension CheckHostTracerouteTests {
    private typealias Standing = NetworkUtilities.LinkStanding

    private static func service(
        _ stub: StubCheckHost, probe: @escaping TracerouteService.Probe, standing: @escaping TracerouteService.Standing,
        tcpProbe: @escaping TracerouteService.TCPProbe = { _, _ in .timeout }, nameOf: @escaping TracerouteService.NameLookup = { _ in nil }
    ) -> TracerouteService {
        TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: probe, linkStanding: standing, tcpProbe: tcpProbe, nameOf: nameOf
        )
    }

    /// Wi-Fi was read in full; a tunnel numbered from public space was not. Its far end and
    /// anything else may be on it, so nothing is named to the remote node.
    @Test("with an interface whose network can't be read, no target is sent to check-host.net", arguments: ["8.8.4.1", "8.8.4.9", "8.8.8.8"])
    func incompleteInterfaceListStaysHere(target: String) async {
        let networks = NetworkUtilities.LocalNetworks(records: [NetworkFixtures.wifi, NetworkFixtures.unreadTunnel])
        let evidence = LinkEvidence(
            interfaces: networks.ipv4, source: Link.wifi.address, gatewayRoutes: [Link.defaultRoute], isInventoryIncomplete: networks.isIPv4Incomplete
        )

        await Self.expectNoRoute(Self.trace(target, probe: Self.echo, evidence: evidence, tcpProbe: Self.tcpReached))
    }

    /// The standing is read before the probe, after it, and before the remote request. The
    /// network changes between two of the readings: whichever way, the target may have
    /// been local at some point, so it is not named to the remote node, and no reading
    /// alone makes it one hop.
    @Test("a target whose standing changes during the trace is not sent to check-host.net, and is not one hop", arguments: [
        [Standing.possiblyLocal, .elsewhere, .elsewhere], [.onLink, .elsewhere, .elsewhere],
        [.elsewhere, .possiblyLocal, .possiblyLocal], [.elsewhere, .onLink, .onLink],
        [.elsewhere, .elsewhere, .possiblyLocal], [.elsewhere, .elsewhere, .onLink]
    ])
    func changedStandingStaysHere(readings: [NetworkUtilities.LinkStanding]) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let taken = Mutex(0)
        let service = Self.service(stub, probe: Self.echo, standing: { _ in
            taken.withLock { index in
                defer { index += 1 }
                return readings[min(index, readings.count - 1)]
            }
        }, tcpProbe: Self.tcpReached)

        let hops = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 3, timeout: 0.2)).value

        #expect(stub.requests.isEmpty)
        #expect(hops.allSatisfy { $0.ipAddress == nil })
        #expect(taken.withLock { $0 } >= 2)
    }

    /// No ICMP socket, so TCP probes trace. The target was on-link at the first two readings
    /// and is not at the third: a connect at TTL 1 is not one hop.
    @Test("a target that stops being on-link before the TCP probes is not one hop", arguments: [
        [Standing.onLink, .onLink, .elsewhere], [.onLink, .onLink, .possiblyLocal]
    ])
    func changedStandingBeforeTheTCPProbes(readings: [NetworkUtilities.LinkStanding]) async {
        let stub = StubCheckHost(submitStatus: 503) { _ in Self.oneHop }
        let taken = Mutex(0)
        let service = Self.service(stub, probe: Self.noSocket, standing: { _ in
            taken.withLock { index in
                defer { index += 1 }
                return readings[min(index, readings.count - 1)]
            }
        }, tcpProbe: Self.tcpReached)

        let hops = await Self.collect(service.trace(host: "192.168.1.40", maxHops: 3, timeout: 0.2)).value

        #expect(hops.map(\.hopNumber) == [1])
        #expect(hops.allSatisfy { $0.ipAddress == nil && $0.isTimeout })
        #expect(stub.requests.isEmpty)
    }

    /// The same, with the probe held while the device changes network, both ways.
    @Test("a network change while the first probe is out keeps the target here", arguments: [true, false])
    func networkChangeDuringTheProbe(startsLocal: Bool) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let gate = Gate()
        let isLocal = Mutex(startsLocal)
        let service = Self.service(stub, probe: { target, ttl, timeout in
            await gate.pass()
            return await Self.echo(target, ttl, timeout)
        }, standing: { _ in isLocal.withLock { $0 } ? .possiblyLocal : .elsewhere }, tcpProbe: Self.tcpReached)

        let collected = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 3, timeout: 0.2))
        await Self.waitUntil { gate.entered >= 1 }
        isLocal.withLock { $0.toggle() }
        gate.open()

        #expect(await collected.value.allSatisfy { $0.ipAddress == nil })
        #expect(stub.requests.isEmpty)
    }

    /// A standing that never changes still goes to the remote node: the readings agree.
    @Test("a target that is elsewhere at every reading is still traced by check-host.net")
    func steadyStandingGoesRemote() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let service = Self.service(stub, probe: Self.echo, standing: { _ in .elsewhere })

        let hops = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 3, timeout: 0.2)).value

        #expect(hops.map(\.ipAddress) == ["8.8.4.1"])
    }

    // MARK: Hops after a stop

    /// A router answers TTL 1, the target answers TTL 2 and above.
    private static let twoHops: TracerouteService.Probe = { target, ttl, _ in
        ttl == 1
            ? ICMPResponse(kind: .timeExceeded(routerIP: "8.8.3.1", originalSequence: 1), sourceIP: "8.8.3.1", rtt: 1)
            : ICMPResponse(kind: .echoReply(sequence: 1), sourceIP: target, rtt: 2)
    }

    /// The trace is stopped while its TTL-2 probe is out, the consumer still listening, and
    /// another trace is started. The first shows nothing of the answer that then arrives.
    @Test("a probe answered after stop shows no hop, and the next trace is whole")
    func probeAnsweredAfterStopShowsNoHop() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let gate = Gate()
        let service = Self.service(stub, probe: { target, ttl, timeout in
            if target == "8.8.4.9", ttl == 2 {
                await gate.pass()
            }
            return await Self.twoHops(target, ttl, timeout)
        }, standing: { _ in .elsewhere })

        let first = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 3, timeout: 0.2))
        await Self.waitUntil { gate.entered >= 1 }
        await service.stop()
        let second = await Self.collect(service.trace(host: "8.8.5.9", maxHops: 3, timeout: 0.2)).value
        gate.open()

        #expect(await first.value.map(\.ipAddress) == ["8.8.3.1"])
        #expect(second.map(\.ipAddress) == ["8.8.3.1", "8.8.5.9"])
        #expect(stub.requests.isEmpty)
    }

    /// The same, stopped while a hop's name is being looked up.
    @Test("a hop whose name arrives after stop is not shown, and the next trace is whole")
    func nameFoundAfterStopShowsNoHop() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let gate = Gate()
        let isFirst = Mutex(true)
        let service = Self.service(stub, probe: Self.twoHops, standing: { _ in .elsewhere }, nameOf: { _ in
            if isFirst.withLock({ $0 }) {
                await gate.pass()
            }
            return "router.example"
        })

        let first = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 3, timeout: 0.2))
        await Self.waitUntil { gate.entered >= 1 }
        await service.stop()
        isFirst.withLock { $0 = false }
        let second = await Self.collect(service.trace(host: "8.8.5.9", maxHops: 3, timeout: 0.2)).value
        gate.open()

        #expect(await first.value.isEmpty)
        #expect(second.map(\.ipAddress) == ["8.8.3.1", "8.8.5.9"])
    }

    /// No ICMP socket, so TCP probes trace. They block; the trace is stopped while one is out.
    @Test("a TCP probe that returns after stop shows no hop")
    func tcpProbeAfterStopShowsNoHop() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let release = DispatchSemaphore(value: 0)
        let probes = Mutex(0)
        let service = Self.service(stub, probe: Self.noSocket, standing: { _ in .possiblyLocal }, tcpProbe: { _, _ in
            probes.withLock { $0 += 1 }
            // Held until the trace has been stopped (10 s at most).
            _ = release.wait(timeout: .now() + 10)
            return .connected(3)
        })

        let collected = await Self.collect(service.trace(host: "192.168.1.40", maxHops: 3, timeout: 0.2))
        await Self.waitUntil { probes.withLock { $0 } >= 1 }
        await service.stop()
        for _ in 0 ..< 3 {
            release.signal()
        }

        #expect(await collected.value.isEmpty)
        #expect(stub.requests.isEmpty)
    }

    // MARK: A netmask whose length hides a set byte

    /// The record hides a /25 gateway route as a /24, which is no more specific than Wi-Fi's
    /// own /24: read loosely, 192.168.1.140 would pass for one hop.
    @Test("a dump whose netmask length hides a set byte proves nothing: no one-hop claim", arguments: [true, false])
    func hiddenNetmaskByteProvesNothing(hasICMPSocket: Bool) async {
        let routes = NetworkUtilities.parseGatewayRoutes(Link.defaultMessage + Link.hiddenNetmaskByteMessage)
        let evidence = Link.evidence(from: Link.wifi, gatewayRoutes: routes)

        #expect(routes == nil)
        #expect(!evidence.isOnLink("192.168.1.140"))
        await Self.expectNoRoute(
            Self.trace("192.168.1.140", probe: hasICMPSocket ? Self.echo : Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached)
        )
    }
}
