import Foundation
import Synchronization
import Testing
@testable import NetMonitorCore

// MARK: - Round 6 (#747): what the remote node is told, how long it is waited for, and whose trace it is

extension CheckHostTracerouteTests {

    /// The name resolves here to an internal host with a public address, on another subnet
    /// behind the ordinary Wi-Fi router. That address is this network's own DNS answer, so
    /// only what was typed is sent, as on main.
    @Test("check-host.net is given what was typed, never the address a name resolved to", arguments: [
        "payroll", "intranet.corp.example", "8.8.4.9"
    ])
    func remoteNodeGetsWhatWasTyped(typed: String) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: Self.echo, linkStanding: Link.evidence(from: Link.wifi).standing(of:), tcpProbe: { _, _ in .timeout }, nameOf: { _ in nil },
            resolve: { $0 == typed ? ["8.8.4.9"] : [] }
        )

        let hops = await Self.collect(service.trace(host: typed, maxHops: 3, timeout: 0.2)).value

        #expect(hops.map(\.ipAddress) == ["8.8.4.1"])
        #expect(stub.requests.first?.contains("host=\(typed)&") == true)
        #expect(typed == "8.8.4.9" || stub.requests.allSatisfy { !$0.contains("8.8.4.9") })
    }

    /// A name that resolves to a local address is traced from here, and not named to anyone.
    @Test("a name that resolves to a private address is not sent to check-host.net")
    func privateNameStaysHere() async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: Self.echo, linkStanding: Link.evidence(from: Link.wifi).standing(of:), tcpProbe: { _, _ in .timeout }, nameOf: { _ in nil },
            resolve: { _ in ["192.168.1.40"] }
        )

        let hops = await Self.collect(service.trace(host: "printer", maxHops: 3, timeout: 0.2)).value

        #expect(hops.map(\.ipAddress) == ["192.168.1.40"])
        #expect(stub.requests.isEmpty)
    }

    /// The public address comes first and is the one traced. The node would look the name up again, so
    /// one local answer keeps it here: a private or carrier-NAT address, or a public one on this device's network.
    @Test("a hostname with any local address stays off check-host.net", arguments: ["10.0.0.5", "100.64.0.1", "8.8.4.77"], [true, false])
    func nameWithALocalAddressStaysHere(other: String, hasICMPSocket: Bool) async {
        let trace = await Self.traceName(standingFor: ["8.8.4.9", "1.1.1.1", other], hasICMPSocket: hasICMPSocket)

        Self.expectReachedOverTCP(trace, at: "8.8.4.9")
    }

    @Test("a name with only public addresses is still traced by check-host.net", arguments: [true, false])
    func nameWithPublicAddressesIsSent(hasICMPSocket: Bool) async {
        let trace = await Self.traceName(standingFor: ["8.8.4.9", "1.1.1.1"], hasICMPSocket: hasICMPSocket)

        #expect(trace.hops.map(\.ipAddress) == ["8.8.4.1"])
        #expect(trace.requests.first?.contains("host=files.example&") == true)
    }

    /// `address` is on this device's networks as the trace begins, and at no later reading.
    static func heldAtStart(_ address: String) -> TracerouteService.LocalAtStart {
        let readings = Mutex(0)
        return {
            let isStart = readings.withLock { count in
                count += 1
                return count == 1
            }
            return { isStart && $0 == address }
        }
    }

    /// Only 8.8.4.77 is on a network this device was on as the trace began.
    private static func traceName(standingFor addresses: [String], hasICMPSocket: Bool) async -> (hops: [TracerouteHop], requests: [String]) {
        let stub = StubCheckHost { _ in oneHop }
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1)),
            probe: hasICMPSocket ? echo : noSocket, linkStanding: { _ in .elsewhere }, tcpProbe: tcpReached, nameOf: { _ in nil },
            resolve: { _ in addresses }, localAtStart: heldAtStart("8.8.4.77")
        )
        let hops = await collect(service.trace(host: "files.example", maxHops: 3, timeout: 0.2)).value
        return (hops, stub.requests)
    }

    /// The result endpoint accepts the request and then says nothing. The wait is bounded
    /// by time, not by 24 polls each with its own timeout.
    @Test("a result endpoint that stops answering is given up on at the time limit")
    func stalledTransportIsBounded() async {
        let stub = StubCheckHost(pollDelay: 4) { _ in Self.oneHop }
        defer { stub.release() }
        var checkHost = CheckHostTraceroute(session: stub.session(), pollAttempts: 24, pollSpacing: .milliseconds(10))
        checkHost.pollLimit = .milliseconds(300)
        let started = ContinuousClock.now

        let hops = await checkHost.hops(to: "8.8.4.9") { true }

        #expect(hops == nil)
        #expect(ContinuousClock.now - started < .milliseconds(2500))
        #expect(stub.polls <= 2)
    }

    /// The next poll would be 5 s away, past the limit.
    @Test("the pause between polls doesn't run past the time limit")
    func pollSpacingIsBounded() async {
        let stub = StubCheckHost { _ in Self.pending }
        var checkHost = CheckHostTraceroute(session: stub.session(), pollAttempts: 24, pollSpacing: .seconds(5))
        checkHost.pollLimit = .seconds(1)
        let started = ContinuousClock.now

        #expect(await checkHost.hops(to: "8.8.4.9") { true } == nil)
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(stub.polls == 1)
    }

    /// The request for a trace takes longer than the whole wait may: no result is asked for.
    @Test("the request for a trace counts towards the time limit")
    func submitCountsTowardsTheLimit() async {
        let stub = StubCheckHost(submitDelay: 4) { _ in Self.oneHop }
        defer { stub.release() }
        var checkHost = CheckHostTraceroute(session: stub.session(), pollAttempts: 24, pollSpacing: .milliseconds(10))
        checkHost.pollLimit = .milliseconds(300)
        let started = ContinuousClock.now

        #expect(await checkHost.hops(to: "8.8.4.9") { true } == nil)
        #expect(ContinuousClock.now - started < .milliseconds(2500))
        #expect(stub.polls == 0)
    }

    @Test("a single stalled request doesn't use more than its own limit")
    func stalledRequestIsGivenUpOn() async {
        let stub = StubCheckHost(pollDelay: 4) { _ in Self.oneHop }
        defer { stub.release() }
        var checkHost = CheckHostTraceroute(session: stub.session(), pollAttempts: 1, pollSpacing: .milliseconds(10))
        checkHost.requestLimit = .milliseconds(200)
        let started = ContinuousClock.now

        #expect(await checkHost.hops(to: "8.8.4.9") { true } == nil)
        #expect(ContinuousClock.now - started < .milliseconds(2500))
    }

    /// Cancelling the trace ends a request that is in flight, not only the gap between polls.
    @Test("cancelling during a stalled request ends the wait at once")
    func cancellingAStalledRequestEndsTheWait() async {
        let stub = StubCheckHost(pollDelay: 4) { _ in Self.oneHop }
        defer { stub.release() }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollAttempts: 24, pollSpacing: .milliseconds(10))
        let wait = Task { await checkHost.hops(to: "8.8.4.9") { !Task.isCancelled } }
        await Self.waitUntil { stub.polls >= 1 }
        let cancelled = ContinuousClock.now

        wait.cancel()

        #expect(await wait.value == nil)
        #expect(ContinuousClock.now - cancelled < .milliseconds(2500))
    }

    /// Only the node that was given the trace can say it is unfinished.
    @Test("a poll with nothing for the node that was asked ends the wait at the first poll", arguments: [
        #"{"error":null}"#, #"{"unrelated":null}"#, #"{"us1.node.check-host.net":null}"#, #"{"error":"limit exceeded"}"#
    ])
    func pollForAnotherNodeEndsTheWait(body: String) async {
        let stub = StubCheckHost { _ in body }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollAttempts: 5, pollSpacing: .milliseconds(1))

        #expect(await checkHost.hops(to: "8.8.4.9") { true } == nil)
        #expect(stub.polls == 1)
    }

    /// A real submit names the node it gave the trace to (#726). Without that, nothing
    /// tells a node's answer from `{"error":null}`, so the request is not waited for.
    @Test("an accepted request that names no node is not waited for", arguments: [
        #"{"ok":1,"request_id":"probe726"}"#, #"{"ok":1,"request_id":"probe726","nodes":{}}"#, #"{"ok":1,"request_id":"probe726","nodes":null}"#
    ])
    func submitWithoutNodesIsNoRoute(submit: String) async {
        let stub = StubCheckHost(submitBody: submit) { poll in poll < 2 ? #"{"error":null}"# : Self.oneHop }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollAttempts: 5, pollSpacing: .milliseconds(1))

        #expect(await checkHost.hops(to: "8.8.4.9") { true } == nil)
        #expect(stub.polls == 0)
    }

    /// The pending-then-ready sequence of a submit that does name its node.
    @Test("a request that names its node is waited for until that node answers")
    func namedNodeIsWaitedFor() async {
        let stub = StubCheckHost { poll in poll < 3 ? Self.pending : Self.oneHop }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollAttempts: 5, pollSpacing: .milliseconds(1))

        #expect(await checkHost.hops(to: "8.8.4.9") { true }?.map(\.ipAddress) == ["8.8.4.1"])
        #expect(stub.polls == 3)
    }

    // MARK: - Poll window

    @Test("the result is asked for over at least 45 seconds")
    func pollWindowCoversASlowResult() {
        let checkHost = CheckHostTraceroute()
        #expect(checkHost.pollSpacing * (checkHost.pollAttempts - 1) >= .seconds(45))
    }

    @Test("the app's own time limit is 60 seconds")
    func timeLimitIsSixtySeconds() {
        #expect(CheckHostTraceroute().pollLimit == .seconds(60))
    }

    @Test("a result that is ready on the 14th poll (27 s at the real spacing) is returned")
    func slowResultIsReturned() async {
        let stub = StubCheckHost { poll in poll < 14 ? Self.pending : Self.oneHop }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1))

        let hops = await checkHost.hops(to: "8.8.4.9") { true }

        #expect(hops?.map(\.ipAddress) == ["8.8.4.1"])
        #expect(stub.polls == 14)
    }

    @Test("stopping the trace ends the wait at the next poll")
    func stoppingEndsTheWait() async {
        let stub = StubCheckHost { _ in Self.pending }
        let checkHost = CheckHostTraceroute(session: stub.session(), pollSpacing: .milliseconds(1))

        let hops = await checkHost.hops(to: "8.8.4.9") { stub.polls < 2 }

        #expect(hops == nil)
        #expect(stub.polls == 2)
    }

    // MARK: Each trace is its own (#751)

    private static func polling(_ stub: StubCheckHost) -> TracerouteService {
        TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollAttempts: 200, pollSpacing: .milliseconds(20)),
            probe: echo, linkStanding: { _ in .elsewhere }, tcpProbe: { _, _ in .timeout }, nameOf: { _ in nil }
        )
    }

    /// Stop, with the consumer still listening and a poll in flight, then start another
    /// trace. The stopped trace's poll then brings a route: it must show none of it, and
    /// the new trace still gets its own.
    @Test("a stopped trace is not revived by the next one, which gets its route")
    func stoppedTraceStaysStopped() async {
        let release = DispatchSemaphore(value: 0)
        let secondMayFinish = Mutex(false)
        let stub = StubCheckHost(requestIDIsHost: true) { _ in Self.pending }
        stub.resultFor = { host in
            guard host == "8.8.4.9" else { return secondMayFinish.withLock { $0 } ? Self.oneHop : Self.pending }
            // The first trace's poll is held until it has been stopped and the second is under way (10 s at most).
            _ = release.wait(timeout: .now() + 10)
            return Self.oneHop
        }
        let service = Self.polling(stub)
        let first = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 2, timeout: 0.2))
        await Self.waitUntil { stub.polls >= 1 }

        await service.stop()
        #expect(await service.isRunning == false)
        let second = await Self.collect(service.trace(host: "8.8.5.9", maxHops: 2, timeout: 0.2))
        // The stub answers one request at a time, so the second trace can't poll while the
        // first one's poll is held; that it is under way is what would revive the first.
        await Self.waitUntil { await service.isRunning }
        release.signal()

        #expect(await first.value.isEmpty)
        secondMayFinish.withLock { $0 = true }
        #expect(await second.value.map(\.ipAddress) == ["8.8.4.1"])
        #expect(await service.isRunning == false)
    }

    /// Two traces at once: whichever ends first, the other still gets its route.
    @Test("one trace ending doesn't end another", arguments: [true, false])
    func tracesEndIndependently(firstEndsFirst: Bool) async {
        // Each trace is told apart by the address it asks about; one gets its route at once,
        // the other only after the first has ended.
        let released = Mutex(false)
        let early = firstEndsFirst ? "8.8.4.9" : "8.8.5.9"
        let stub = StubCheckHost(requestIDIsHost: true) { _ in Self.pending }
        stub.resultFor = { host in host == early || released.withLock { $0 } ? Self.oneHop : Self.pending }
        let service = Self.polling(stub)

        let first = await Self.collect(service.trace(host: "8.8.4.9", maxHops: 2, timeout: 0.2))
        let second = await Self.collect(service.trace(host: "8.8.5.9", maxHops: 2, timeout: 0.2))
        let earlyHops = await (firstEndsFirst ? first : second).value
        #expect(await service.isRunning)
        released.withLock { $0 = true }
        let lateHops = await (firstEndsFirst ? second : first).value

        #expect(earlyHops.map(\.ipAddress) == ["8.8.4.1"])
        #expect(lateHops.map(\.ipAddress) == ["8.8.4.1"])
        #expect(await service.isRunning == false)
    }

    // MARK: Stopped before it is read (#938)

    /// Stop can land after the view's own check: before `trace()` is called, before the first
    /// read, or once that read has started the trace. Whatever answers the first probe, the name
    /// isn't looked up and nothing goes to the target or to check-host.net.
    @Test("a trace stopped before its name is looked up sends nothing, and ends", arguments: [
        "cancelled before trace()", "cancelled before the first read", "stop() before the first read", "never read",
        "cancelled just before the lookup"
    ], ["echo", "silence", "no ICMP socket"])
    func stoppedBeforeTheLookupSendsNothing(how: String, socket: String) async {
        let stub = StubCheckHost { _ in Self.oneHop }
        let lookups = Mutex(0), probes = Mutex(0)
        let reader = Mutex<Task<Void, Never>?>(nil)
        let service = TracerouteService(
            checkHost: CheckHostTraceroute(session: stub.session(), pollAttempts: 3, pollSpacing: .milliseconds(1)),
            probe: { target, ttl, timeout in
                guard socket != "no ICMP socket" else { return nil }
                probes.withLock { $0 += 1 }
                return socket == "echo" ? await Self.echo(target, ttl, timeout) : ICMPResponse(kind: .timeout, sourceIP: nil, rtt: 0)
            },
            linkStanding: { _ in .elsewhere },
            tcpProbe: { _, _ in
                probes.withLock { $0 += 1 }
                return .timeout
            },
            nameOf: { _ in nil },
            resolve: { _ in
                lookups.withLock { $0 += 1 }
                return ["8.8.4.9"]
            },
            localAtStart: {
                if how == "cancelled just before the lookup" { reader.withLock { $0 }?.cancel() }
                return { _ in false }
            }
        )

        let (published, publish) = AsyncStream.makeStream(of: Void.self)
        let trace = Task {
            if how == "cancelled just before the lookup" { for await _ in published { break } } // until `reader` holds this task
            if how == "cancelled before trace()" { withUnsafeCurrentTask { $0?.cancel() } }
            let stream = await service.trace(host: "example.test", maxHops: 3, timeout: 0.2)
            if how == "cancelled before the first read" { withUnsafeCurrentTask { $0?.cancel() } }
            if how == "stop() before the first read" { await service.stop() }
            // Time for a trace that doesn't wait for its reader to send. A task of its own, because this one may be cancelled.
            await Task.detached { try? await Task.sleep(for: .milliseconds(200)) }.value
            guard how != "never read" else { return }
            for await _ in stream {}
        }
        reader.withLock { $0 = trace }
        publish.yield()
        await trace.value
        await Self.waitUntil { await !service.isRunning }

        #expect(lookups.withLock { $0 } == 0)
        #expect(probes.withLock { $0 } == 0)
        #expect(stub.requests.isEmpty)
    }
}
