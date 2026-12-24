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

        await Self.expectReachedOverTCP(Self.trace(target, probe: Self.echo, evidence: evidence, tcpProbe: Self.tcpReached), at: target)
    }

    /// The standing is read before the probe, after it, and before the remote request. The
    /// network changes between two of the readings: whichever way, the target may have
    /// been local at some point, so it is not named to the remote node. The echo proves
    /// nothing, and the hop shown is TCP's.
    @Test("a target whose standing changes during the trace is not sent to check-host.net, and is shown when TCP reaches it", arguments: [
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

        Self.expectReachedOverTCP((hops, stub.requests), at: "8.8.4.9")
        #expect(taken.withLock { $0 } >= 2)
    }

    /// No ICMP socket, so TCP probes trace. The target was on-link at the first two readings
    /// and is not at the third: it may be local, so a connect at TTL 1 is shown, as on main.
    @Test("a target that stops being on-link before the TCP probes is shown when TCP reaches it", arguments: [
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

        Self.expectReachedOverTCP((hops, stub.requests), at: "192.168.1.40")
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

        await Self.expectReachedOverTCP((collected.value, stub.requests), at: "8.8.4.9")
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

    /// No ICMP socket, so TCP probes trace. Each blocks; the trace is stopped while the
    /// first is out. That one returns, and no other is sent.
    @Test("a trace stopped during its first TCP probe sends no more probes and shows no hop")
    func stopDuringTheFirstTCPProbe() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let release = DispatchSemaphore(value: 0)
        let probes = Mutex(0)
        let service = Self.service(stub, probe: Self.noSocket, standing: { _ in .possiblyLocal }, tcpProbe: { _, _ in
            // Only the first is held, until the trace has been stopped (10 s at most).
            if probes.withLock({ count in count += 1
            return count }) == 1 {
                _ = release.wait(timeout: .now() + 10)
            }
            return .connected(3)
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
    @Test("a dump whose netmask length hides a set byte proves nothing, and the target is shown when TCP reaches it", arguments: [true, false])
    func hiddenNetmaskByteProvesNothing(hasICMPSocket: Bool) async {
        let routes = NetworkUtilities.parseGatewayRoutes(Link.defaultMessage + Link.hiddenNetmaskByteMessage)
        let evidence = Link.evidence(from: Link.wifi, gatewayRoutes: routes)

        #expect(routes == nil)
        #expect(!evidence.isOnLink("192.168.1.140"))
        await Self.expectReachedOverTCP(
            Self.trace("192.168.1.140", probe: hasICMPSocket ? Self.echo : Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached),
            at: "192.168.1.140"
        )
    }

    // MARK: Round 8: the network changes during resolution, or during a later TTL-1 probe

    private static let lost = ICMPResponse(kind: .timeout, sourceIP: nil, rtt: 0)

    /// The name is resolved while the device is on a LAN numbered from public space, and
    /// the answer comes back after it has left. Every later reading is of the new network,
    /// where the address is elsewhere. Either the networks read before resolution hold the
    /// address, or the change counter moved (the device may be back where it started, so
    /// the networks alone would show nothing): the address is not named to the remote node.
    @Test("a name resolved across a network change is not sent to check-host.net", arguments: [
        (true, false), (false, true), (true, true)
    ])
    func nameResolvedAcrossANetworkChange(heldAtStart: Bool, changeIsCounted: Bool) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let release = DispatchSemaphore(value: 0)
        let isResolving = Mutex(false)
        let counter = JoinGeneration()
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: Self.echo, linkStanding: { _ in .elsewhere }, tcpProbe: Self.tcpReached, nameOf: { _ in nil },
            resolve: { _ in
                isResolving.withLock { $0 = true }
                // Held until the network has changed (10 s at most).
                _ = release.wait(timeout: .now() + 10)
                return "8.8.4.9"
            },
            generation: counter, localAtStart: { { _ in heldAtStart } }
        )

        let collected = await Self.collect(service.trace(host: "printer", maxHops: 3, timeout: 0.2))
        await Self.waitUntil { isResolving.withLock { $0 } }
        if changeIsCounted { counter.advance() }
        release.signal()

        await Self.expectReachedOverTCP((collected.value, stub.requests), at: "8.8.4.9")
    }

    /// With no change, the same name still goes to the remote node by its address.
    @Test("a name resolved with no network change is still traced by check-host.net")
    func nameResolvedOnASteadyNetwork() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let counter = JoinGeneration()
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: Self.echo, linkStanding: { _ in .elsewhere }, tcpProbe: Self.tcpReached, nameOf: { _ in nil },
            resolve: { _ in "8.8.4.9" }, generation: counter, localAtStart: { { _ in false } }
        )

        let hops = await Self.collect(service.trace(host: "example.test", maxHops: 3, timeout: 0.2)).value

        #expect(hops.map(\.ipAddress) == ["8.8.4.1"])
    }

    /// The first probe is lost while the target is on-link, so the trace probes TTL 1
    /// again. The network changes while that probe is out, and then an echo arrives: the
    /// evidence from before the change doesn't make it one hop. The change shows either in
    /// the standing or, when the device is back where it was, only in the change counter.
    @Test("an echo to a later TTL-1 probe, after the network changed, is not one hop: the hop shown is the one TCP reaches", arguments: [true, false])
    func laterTTL1EchoAfterANetworkChange(standingChanges: Bool) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let gate = Gate()
        let calls = Mutex(0)
        let standing = Mutex(Standing.onLink)
        let counter = JoinGeneration()
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: { target, ttl, timeout in
                // The peek is lost; the trace's own TTL-1 probe is held, then answered.
                guard calls.withLock({ count in count += 1
                return count }) > 1 else { return Self.lost }
                await gate.pass()
                return await Self.echo(target, ttl, timeout)
            },
            linkStanding: { _ in standing.withLock { $0 } }, tcpProbe: Self.tcpReached, nameOf: { _ in nil }, generation: counter
        )

        let collected = await Self.collect(service.trace(host: "192.168.1.40", maxHops: 3, timeout: 0.2))
        await Self.waitUntil { gate.entered >= 1 }
        if standingChanges {
            standing.withLock { $0 = .elsewhere }
        } else {
            counter.advance()
        }
        gate.open()

        await Self.expectReachedOverTCP((collected.value, stub.requests), at: "192.168.1.40")
    }

    /// The same with no ICMP socket: the first TCP connect is out when the network changes.
    @Test("a TCP connect at TTL 1 that returns after the network changed is shown, with no remote request", arguments: [true, false])
    func tcpConnectAfterANetworkChange(standingChanges: Bool) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let release = DispatchSemaphore(value: 0)
        let calls = Mutex(0)
        let standing = Mutex(Standing.onLink)
        let counter = JoinGeneration()
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: Self.noSocket, linkStanding: { _ in standing.withLock { $0 } },
            tcpProbe: { _, _ in
                // Only the first connect is held, until the network has changed (10 s at most).
                if calls.withLock({ count in count += 1
                return count }) == 1 {
                    _ = release.wait(timeout: .now() + 10)
                }
                return .connected(3)
            },
            nameOf: { _ in nil }, generation: counter
        )

        let collected = await Self.collect(service.trace(host: "192.168.1.40", maxHops: 3, timeout: 0.2))
        await Self.waitUntil { calls.withLock { $0 } >= 1 }
        if standingChanges {
            standing.withLock { $0 = .elsewhere }
        } else {
            counter.advance()
        }
        release.signal()

        await Self.expectReachedOverTCP((collected.value, stub.requests), at: "192.168.1.40")
    }

    /// With no change, a lost peek followed by an echo at TTL 1 is still one hop.
    @Test("an echo to a later TTL-1 probe on a steady network is one hop")
    func laterTTL1EchoOnASteadyNetwork() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let calls = Mutex(0)
        let service = Self.service(stub, probe: { target, ttl, timeout in
            guard calls.withLock({ count in count += 1
            return count }) > 1 else { return Self.lost }
            return await Self.echo(target, ttl, timeout)
        }, standing: { _ in .onLink })

        let hops = await Self.collect(service.trace(host: "192.168.1.40", maxHops: 3, timeout: 0.2)).value

        #expect(hops.map(\.ipAddress) == ["192.168.1.40"])
        #expect(stub.requests.isEmpty)
    }

    /// An interface whose IPv4 netmask has a gap: nothing shows a target is elsewhere.
    @Test("with an interface whose IPv4 netmask has a gap, no target is sent to check-host.net", arguments: ["8.8.4.9", "8.8.8.8"])
    func gappedIPv4NetmaskStaysHere(target: String) async {
        let gapped = NetworkFixtures.Record(family: AF_INET, address: NetworkFixtures.ipv4("8.8.4.20"), netmask: [255, 0, 255, 0])
        let networks = NetworkUtilities.LocalNetworks(records: [NetworkFixtures.wifi, gapped])
        let evidence = LinkEvidence(
            interfaces: networks.ipv4, source: Link.wifi.address, gatewayRoutes: [Link.defaultRoute], isInventoryIncomplete: networks.isIPv4Incomplete
        )

        await Self.expectReachedOverTCP(Self.trace(target, probe: Self.echo, evidence: evidence, tcpProbe: Self.tcpReached), at: target)
    }

    // MARK: Round 9: the last word is at the request, each TCP answer is weighed, stop during resolution

    /// Three readings say elsewhere (before the peek, after it, and where the remote node
    /// is chosen). The network changes after that choice and before the request is sent:
    /// by the standing, or only by the change count (the device is back where it was).
    @Test("a network change after the remote node is chosen and before the request is sent keeps the address here", arguments: [true, false])
    func networkChangeBetweenTheChoiceAndTheRequest(standingChanges: Bool) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let readings = Mutex(0)
        let counter = JoinGeneration()
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: Self.echo,
            linkStanding: { _ in
                // The fourth reading is the one taken where the request is sent.
                let reading = readings.withLock { count in
                    count += 1
                    return count
                }
                guard reading > 3 else { return .elsewhere }
                if standingChanges { return .possiblyLocal }
                counter.advance()
                return .elsewhere
            },
            tcpProbe: Self.tcpReached, nameOf: { _ in nil }, generation: counter
        )

        let hops = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 3, timeout: 0.2)).value

        #expect(readings.withLock { $0 } >= 4)
        Self.expectReachedOverTCP((hops, stub.requests), at: "8.8.4.9")
    }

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

        #expect(await checkHost.hops(to: "8.8.4.9", maySend: { false }) { true } == nil)
        #expect(stub.requests.isEmpty)
        #expect(await checkHost.hops(to: "8.8.4.9", maySend: { true }) { true }?.map(\.ipAddress) == ["8.8.4.1"])
    }

    /// No ICMP socket. The first TCP connect at TTL 1 answers while the target reads as
    /// elsewhere; it reads on-link again before the batch ends, and the change count
    /// never moves. The readings disagree, so the target may be local, and it is shown.
    @Test("a target that reads elsewhere for only part of the TTL-1 TCP batch is shown")
    func tcpAnswerWhileElsewhere() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let probes = Mutex(0)
        let service = Self.service(stub, probe: Self.noSocket, standing: { _ in
            // Elsewhere only between the first connect returning and the second starting.
            probes.withLock { $0 } == 1 ? .elsewhere : .onLink
        }, tcpProbe: { _, _ in
            probes.withLock { $0 += 1 }
            return .connected(3)
        })

        let hops = await Self.collect(service.trace(host: "192.168.1.40", maxHops: 3, timeout: 0.2)).value

        Self.expectReachedOverTCP((hops, stub.requests), at: "192.168.1.40")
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
            tcpProbe: { _, _ in
                sent.withLock { $0 += 1 }
                return .connected(3)
            },
            nameOf: { _ in nil },
            resolve: { _ in
                isResolving.withLock { $0 = true }
                // Held until the trace has been stopped (3 s at most).
                _ = release.wait(timeout: .now() + 3)
                return "8.8.4.9"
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
    /// the remote node, and it is shown when TCP reaches it.
    @Test("an address on a loopback interface is not sent to check-host.net")
    func loopbackAliasStaysHere() async {
        let evidence = LinkEvidence(
            interfaces: [Link.wifi], source: Link.address("8.8.4.77"), gatewayRoutes: [Link.defaultRoute],
            ownAddresses: [Link.address("8.8.4.77")]
        )

        await Self.expectReachedOverTCP(Self.trace("8.8.4.77", probe: Self.echo, evidence: evidence, tcpProbe: Self.tcpReached), at: "8.8.4.77")
        await Self.expectReachedOverTCP(Self.trace("8.8.4.77", probe: Self.noSocket, evidence: evidence, tcpProbe: Self.tcpReached), at: "8.8.4.77")
    }

    /// The same when the alias is known only from the interfaces read as the trace began.
    @Test("an address held as the trace began is not sent to check-host.net, though every later reading says elsewhere")
    func addressHeldAtStartStaysHere() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: Self.echo, linkStanding: { _ in .elsewhere }, tcpProbe: Self.tcpReached, nameOf: { _ in nil },
            localAtStart: { { $0 == "8.8.4.77" } }
        )

        let hops = await Self.collect(service.trace(host: "8.8.4.77", maxHops: 3, timeout: 0.2)).value

        Self.expectReachedOverTCP((hops, stub.requests), at: "8.8.4.77")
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

    /// A result whose hops all name no host is no route, so the trace goes on to its TCP fallback.
    @Test("a remote result of blank hosts is no route, and the TCP fallback runs")
    func blankRemoteResultFallsBackToTCP() async {
        let stub = StubCheckHost { _ in #"{"ir1.node.check-host.net":[[[{"host":" ","query_times":["1.5"]}],[{"host":""}]]]}"# }
        let probes = Mutex(0)
        let service = Self.service(stub, probe: Self.noSocket, standing: { _ in .elsewhere }, tcpProbe: { _, ttl in
            probes.withLock { $0 += 1 }
            return ttl >= 2 ? .connected(3) : .timeout
        })

        let hops = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 3, timeout: 0.2)).value

        #expect(!stub.requests.isEmpty)
        #expect(probes.withLock { $0 } > 0)
        #expect(hops.last?.ipAddress == "8.8.4.9")
    }
}
