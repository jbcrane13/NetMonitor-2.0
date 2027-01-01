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
        tcpProbe: @escaping TracerouteService.TCPProbe = { _ in .timeout }, nameOf: @escaping TracerouteService.NameLookup = { _ in nil }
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

        await Self.expectOnlyReachable(Self.trace(target, probe: Self.echo, evidence: evidence, tcpProbe: Self.tcpReached))
    }

    /// The standing is read before the probe, after it, and for the offer; in the tap, before the request and at it. The
    /// network changes between two of the readings: whichever way, the target may have been
    /// local at some point, so it is neither offered nor sent.
    @Test("a target whose standing changes during the trace or the tap is not sent to check-host.net", arguments: [
        [Standing.possiblyLocal, .elsewhere, .elsewhere], [.onLink, .elsewhere, .elsewhere],
        [.elsewhere, .possiblyLocal, .possiblyLocal], [.elsewhere, .onLink, .onLink],
        [.elsewhere, .elsewhere, .possiblyLocal], [.elsewhere, .elsewhere, .onLink]
    ])
    func changedStandingStaysHere(readings: [NetworkUtilities.LinkStanding]) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        func service(_ readings: [NetworkUtilities.LinkStanding]) -> TracerouteService {
            let taken = Mutex(0)
            return Self.service(stub, probe: Self.echo, standing: { _ in
                taken.withLock { index in
                    defer { index += 1 }
                    return readings[min(index, readings.count - 1)]
                }
            })
        }

        await Self.expectOnlyReachable(Self.report(service(readings)))
        await Self.expectNotSent(service([readings[0], readings[2]]), stub)
    }

    /// The same, with the probe held while the device changes network, both ways, and then a change within the tap.
    @Test("a network change while the first probe is out, or during the tap, keeps the target here", arguments: [true, false])
    func networkChangeDuringTheProbe(startsLocal: Bool) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let gate = Gate()
        let isLocal = Mutex(startsLocal)
        let service = Self.service(stub, probe: { target, ttl, timeout in
            await gate.pass()
            return await Self.echo(target, ttl, timeout)
        }, standing: { _ in isLocal.withLock { $0 } ? .possiblyLocal : .elsewhere })

        let collected = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 3, timeout: 0.2))
        await Self.waitUntil { gate.entered >= 1 }
        isLocal.withLock { $0.toggle() }
        gate.open()
        await Self.expectOnlyReachable(collected.value)

        let isFirst = Mutex(true)
        await Self.expectNotSent(Self.service(stub, probe: Self.echo, standing: { _ in
            let isLocalNow = isFirst.withLock { first in
                defer { first = false }
                return first == startsLocal
            }
            return isLocalNow ? .possiblyLocal : .elsewhere
        }), stub)
    }

    /// A standing that never changes goes to the remote node after the tap: the readings agree.
    @Test("a target that is elsewhere at every reading goes to check-host.net after the tap")
    func steadyStandingGoesRemote() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let service = Self.service(stub, probe: Self.echo, standing: { _ in .elsewhere })

        #expect(await Self.ask(service, stub).answer.hops?.map(\.ipAddress) == ["8.8.4.1"])
    }

    @Test("a later address seen only after the peek keeps the TCP fallback local")
    func laterAddressSeenOnlyAfterThePeekStaysLocal() async {
        let first = "8.8.4.9"
        let later = "1.1.1.1"
        let stub = StubCheckHost { _ in Self.oneHop }
        let generation = JoinGeneration()
        let startGeneration = generation.value
        let progress = Mutex((tcpTargets: [String](), readingsAfterPeek: 0))
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: Self.noSocket,
            linkStanding: { _ in
                progress.withLock { reading in
                    if !reading.tcpTargets.isEmpty { reading.readingsAfterPeek += 1 }
                }
                return .elsewhere
            },
            tcpProbe: { address in
                progress.withLock { $0.tcpTargets.append(address) }
                return .connected(3)
            },
            nameOf: { _ in nil },
            resolve: { _ in [first, later] },
            generation: generation,
            localAtStart: {
                // Count standing reads separately so missing a snapshot cannot move the fixture to a later read.
                let afterPeek = progress.withLock { $0.readingsAfterPeek == 1 }
                return { afterPeek && $0 == later }
            }
        )

        let report = await Self.report(service, "files.example")

        #expect(progress.withLock { $0.tcpTargets } == [first])
        #expect(generation.value == startGeneration)
        Self.expectOnlyReachable(report)
        #expect(stub.requests.isEmpty)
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

        let stopped = await first.value
        #expect(stopped.hops.map(\.ipAddress) == ["8.8.3.1"])
        #expect(stopped.targetID == nil && stopped.texts.isEmpty, "a stopped trace has no end (#1170)")
        #expect(second.hops.map(\.ipAddress) == ["8.8.3.1", "8.8.5.9"])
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
        #expect(second.hops.map(\.ipAddress) == ["8.8.3.1", "8.8.5.9"])
    }

    /// No ICMP socket, so a TCP probe asks. It blocks; the trace is stopped while it is out.
    @Test("a trace stopped during its TCP probe sends no more probes and shows no hop", arguments: [true, false])
    func stopDuringTheFirstTCPProbe(isAnswered: Bool) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let release = DispatchSemaphore(value: 0)
        let probes = Mutex(0)
        let service = Self.service(stub, probe: Self.noSocket, standing: { _ in .possiblyLocal }, tcpProbe: { _ in
            probes.withLock { $0 += 1 }
            // Held until the trace has been stopped (10 s at most).
            _ = release.wait(timeout: .now() + 10)
            return isAnswered ? .connected(3) : .timeout
        })

        let collected = await Self.collect(service.trace(host: "192.168.1.40", maxHops: 3, timeout: 0.2))
        await Self.waitUntil { probes.withLock { $0 } >= 1 }
        await service.stop()
        release.signal()

        #expect(await collected.value.isEmpty)
        #expect(probes.withLock { $0 } == 1)
        #expect(stub.requests.isEmpty)
    }

    // MARK: A netmask whose length hides a set byte

    /// The record hides a /25 gateway route as a /24, which is no more specific than Wi-Fi's
    /// own /24: read loosely, 192.168.1.140 would pass for one hop.
    @Test("a dump whose netmask length hides a set byte proves nothing, and the target is only shown as reachable", arguments: [true, false])
    func hiddenNetmaskByteProvesNothing(hasICMPSocket: Bool) async {
        let routes = NetworkUtilities.parseGatewayRoutes(Link.defaultMessage + Link.hiddenNetmaskByteMessage)
        let evidence = Link.evidence(from: Link.wifi, gatewayRoutes: routes)

        #expect(routes == nil)
        #expect(!evidence.isOnLink("192.168.1.140"))
        await Self.expectOnlyReachable(
            Self.trace("192.168.1.140", probe: hasICMPSocket ? Self.echo : Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached)
        )
    }

    // MARK: Round 8: the network changes during resolution

    /// The name is resolved while the device is on a LAN numbered from public space, and
    /// the answer comes back after it has left. Every later reading is of the new network,
    /// where the address is elsewhere. Either the networks read before resolution hold the
    /// address, or the change counter moved (the device may be back where it started, so
    /// the networks alone would show nothing): the address is not named to the remote node.
    @Test("a name resolved across a network change, in the trace or in the tap, is not sent to check-host.net", arguments: [
        (true, false), (false, true), (true, true)
    ])
    func nameResolvedAcrossANetworkChange(heldAtStart: Bool, changeIsCounted: Bool) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let hasLeft = Mutex(false)
        let counter = JoinGeneration()
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: Self.echo, linkStanding: { _ in .elsewhere }, tcpProbe: Self.tcpReached, nameOf: { _ in nil },
            resolve: { _ in
                hasLeft.withLock { $0 = true }
                if changeIsCounted { counter.advance() }
                return ["8.8.4.9"]
            },
            generation: counter, localAtStart: {
                let isHeld = heldAtStart && !hasLeft.withLock { $0 }
                return { isHeld && $0 == "8.8.4.9" }
            }
        )

        await Self.expectOnlyReachable(Self.report(service, "printer"))
        hasLeft.withLock { $0 = false }
        await Self.expectNotSent(service, stub, "printer")
    }

    /// With no change, the same name goes to the remote node after the tap.
    @Test("a name resolved with no network change goes to check-host.net after the tap")
    func nameResolvedOnASteadyNetwork() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let counter = JoinGeneration()
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: Self.echo, linkStanding: { _ in .elsewhere }, tcpProbe: Self.tcpReached, nameOf: { _ in nil },
            resolve: { _ in ["8.8.4.9"] }, generation: counter, localAtStart: { { _ in false } }
        )

        #expect(await Self.ask(service, stub, "example.test").answer.hops?.map(\.ipAddress) == ["8.8.4.1"])
    }

    /// An interface whose IPv4 netmask has a gap: nothing shows a target is elsewhere.
    @Test("with an interface whose IPv4 netmask has a gap, no target is sent to check-host.net", arguments: ["8.8.4.9", "8.8.8.8"])
    func gappedIPv4NetmaskStaysHere(target: String) async {
        let gapped = NetworkFixtures.Record(family: AF_INET, address: NetworkFixtures.ipv4("8.8.4.20"), netmask: [255, 0, 255, 0])
        let networks = NetworkUtilities.LocalNetworks(records: [NetworkFixtures.wifi, gapped])
        let evidence = LinkEvidence(
            interfaces: networks.ipv4, source: Link.wifi.address, gatewayRoutes: [Link.defaultRoute], isInventoryIncomplete: networks.isIPv4Incomplete
        )

        await Self.expectOnlyReachable(Self.trace(target, probe: Self.echo, evidence: evidence, tcpProbe: Self.tcpReached))
    }

    // MARK: Round 9: the last word is at the request (see also `localAtTheTap`), stop during resolution

    @Test("text that isn't an address is not for a remote node", arguments: ["", "printer", "8.8.8", "8.8.8.8.8", "8.8.8.8 "])
    func unreadableAddressIsNotForARemoteNode(text: String) {
        #expect(!CheckHostTraceroute.canReach(text))
        #expect(CheckHostTraceroute.canReach("8.8.8.8"))
    }

    /// The client itself: told at the request that it may not send, it sends nothing.
    @Test("check-host.net is sent nothing when the last word at the request is no")
    func submitIsAuthorisedWhereItIsSent() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1))

        #expect(await checkHost.route(to: "8.8.4.9", maySend: { false }) { true } == nil)
        #expect(stub.requests.isEmpty)
        #expect(await checkHost.route(to: "8.8.4.9", maySend: { true }) { true }?.hops.map(\.ipAddress) == ["8.8.4.1"])
    }

    /// The name is being resolved when the trace is stopped. Once the answer is back,
    /// nothing is sent: no probe, no TCP connect, no remote request, and no hop is shown.
    @Test("a trace stopped while its name is being resolved sends no probe and shows nothing")
    func stopDuringResolution() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let release = DispatchSemaphore(value: 0)
        let isResolving = Mutex(false)
        let sent = Mutex(0)
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: { target, ttl, timeout in
                sent.withLock { $0 += 1 }
                return await Self.echo(target, ttl, timeout)
            },
            linkStanding: { _ in .elsewhere },
            tcpProbe: { _ in
                sent.withLock { $0 += 1 }
                return .connected(3)
            },
            nameOf: { _ in nil },
            resolve: { _ in
                isResolving.withLock { $0 = true }
                // Held until the trace has been stopped (3 s at most).
                _ = release.wait(timeout: .now() + 3)
                return ["8.8.4.9"]
            }
        )

        let collected = await Self.collect(service.trace(host: "example.test", maxHops: 3, timeout: 0.2))
        await Self.waitUntil { isResolving.withLock { $0 } }
        await service.stop()
        release.signal()

        #expect(await collected.value.isEmpty)
        #expect(sent.withLock { $0 } == 0)
        #expect(stub.requests.isEmpty)
    }

    // MARK: Round 10: loopback aliases, and hops that name no host

    /// A public address on a loopback interface is this device's own: it is not named to
    /// the remote node, and it is only shown as reachable.
    @Test("an address on a loopback interface is not sent to check-host.net")
    func loopbackAliasStaysHere() async {
        let evidence = LinkEvidence(
            interfaces: [Link.wifi], source: Link.address("8.8.4.77"), gatewayRoutes: [Link.defaultRoute],
            ownAddresses: [Link.address("8.8.4.77")]
        )

        await Self.expectOnlyReachable(Self.trace("8.8.4.77", probe: Self.echo, evidence: evidence, tcpProbe: Self.tcpReached))
        await Self.expectOnlyReachable(Self.trace("8.8.4.77", probe: Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached))
    }

    /// The same when the alias is known only from the interfaces read as the trace, or the tap, began.
    @Test("an address held as the trace or the tap began is not sent to check-host.net, though every later reading says elsewhere")
    func addressHeldAtStartStaysHere() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        func service() -> TracerouteService {
            TracerouteService(
                checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
                probe: Self.echo, linkStanding: { _ in .elsewhere }, tcpProbe: Self.tcpReached, nameOf: { _ in nil },
                localAtStart: Self.heldAtStart("8.8.4.77")
            )
        }

        await Self.expectOnlyReachable(Self.report(service(), "8.8.4.77"))
        await Self.expectNotSent(service(), stub, "8.8.4.77")
    }

    private static func parsed(_ body: String) -> [TracerouteHop]? {
        guard case .hops(let hops) = CheckHostTraceroute.parseResult(Data(body.utf8)) else { return nil }
        return hops
    }

    @Test("a hop whose host is empty or blank did not answer", arguments: ["", " ", "\\t", " \\n "])
    func blankHostIsNoAnswer(host: String) {
        let hops = Self.parsed(#"{"n":[[[{"host":""# + host + #"","query_times":["1.5"]}]]]}"#)

        #expect(hops?.map(\.isTimeout) == [true])
        #expect(hops?.first?.ipAddress == nil)
        #expect(hops?.first?.hostname == nil)
    }

    @Test("a hop shows the first answer that names a host, with its own times, and the host is trimmed")
    func laterValidAnswerIsShown() {
        let hops = Self.parsed(#"{"n":[[[{"host":"  ","query_times":["9.9"]},{"host":" 8.8.4.1 ","query_times":["1.5"]}]]]}"#)

        #expect(hops?.map(\.ipAddress) == ["8.8.4.1"])
        #expect(hops?.first?.times == [1.5])
        #expect(hops?.first?.isTimeout == false)
    }

    @Test("a remote result of blank hosts is no route")
    func blankRemoteResultIsNoRoute() async {
        let stub = StubCheckHost { _ in #"{"ir1.node.check-host.net":[[[{"host":" ","query_times":["1.5"]}],[{"host":""}]]]}"# }
        let trace = await Self.ask(Self.service(stub, probe: Self.noSocket, standing: { _ in .elsewhere }), stub)

        #expect(!trace.requests.isEmpty)
        #expect(trace.answer.hops == nil)
    }
}
