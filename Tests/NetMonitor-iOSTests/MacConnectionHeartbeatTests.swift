import Testing
import Foundation
import Network
import NetMonitorCore
@testable import NetMonitor_iOS

@Suite("Companion heartbeat liveness (#831)", .serialized)
@MainActor
struct MacConnectionHeartbeatTests {
    enum Inbound: CaseIterable {
        case silent, active
    }

    /// A permitted transport with controllable completion delivery, at the same boundary as Network.framework.
    @MainActor
    private final class Transport {
        struct Held {
            let message: CompanionMessage
            let connection: NWConnection
            let completion: @Sendable (NWError?) -> Void
        }

        var frames: [CompanionMessage] = []
        var pending: [Held] = []
        var stalledCommandConnection: NWConnection?

        var heartbeatCount: Int { frames.filter { $0.logName == "heartbeat" }.count }

        func send(_ connection: NWConnection, _ data: Data, _ completion: NWConnection.SendCompletion) {
            if let message = try? JSONDecoder().decode(CompanionMessage.self, from: data.dropFirst(4)) {
                frames.append(message)
                if shouldHold(message, connection: connection), case .contentProcessed(let callback) = completion {
                    pending.append(Held(message: message, connection: connection, completion: callback))
                    return
                }
            }
            connection.send(content: data, completion: completion)
        }

        private func shouldHold(_ message: CompanionMessage, connection: NWConnection) -> Bool {
            switch message {
            case .heartbeat: true
            case .command(let payload): connection === stalledCommandConnection && [.scanDevices, .refreshDevices].contains(payload.action)
            default: false
            }
        }

        // Mirrors the loopback-proven transport contract, after observing that the app actually cancelled the socket.
        var pendingConnectionsCancelled: Bool {
            !pending.isEmpty && pending.allSatisfy { item in
                if case .cancelled = item.connection.state { return true }
                return false
            }
        }

        func completeAll() {
            let waiting = pending
            pending = []
            waiting.forEach { $0.completion(.posix(.ECANCELED)) }
        }
    }

    @MainActor
    private final class TickClock {
        var wall = Date()
        var uptime = ContinuousClock.now
        private(set) var pauseCount = 0
        private var waiting: CheckedContinuation<Void, Never>?

        func pause() async {
            guard !Task.isCancelled else { return }
            await withCheckedContinuation { continuation in
                waiting = continuation
                pauseCount += 1
            }
        }

        func tick(after seconds: Int = 0) async throws {
            await waitUntil({ self.waiting != nil }, timeout: stallTolerance)
            let waiter = try #require(waiting, "A pending send must leave the next heartbeat tick scheduled")
            waiting = nil
            wall.addTimeInterval(Double(seconds))
            uptime += .seconds(seconds)
            waiter.resume()
        }

        func stop() {
            waiting?.resume()
            waiting = nil
        }
    }

    @MainActor
    private final class ModelRoute {
        weak var service: MacConnectionService?

        func send(_ message: CompanionMessage, _ link: UUID, _ wanted: @escaping @Sendable () -> Bool) async -> Bool {
            await service?.sendModel(message, on: link, if: wanted) ?? false
        }
    }

    @MainActor
    private struct Fixture {
        let service: MacConnectionService
        let mac: FakeCompanionMac
        let model: CompanionModelClient
        let route: ModelRoute
        let clock: TickClock
        let transport: Transport

        func finish() {
            service.disconnect()
            clock.stop()
            transport.completeAll()
            mac.stop()
        }

        func holdFirstHeartbeat(after seconds: Int = 0) async throws {
            try await clock.tick(after: seconds)
            await waitUntil({ transport.heartbeatCount == 1 }, timeout: stallTolerance)
            try #require(transport.pending.count == 1)
        }

        func receiveHeartbeat() async throws {
            try await service.processIncomingDataForTesting(CompanionMessage.heartbeat(HeartbeatPayload()).encodeLengthPrefixed())
        }
    }

    private func connected() async throws -> Fixture {
        let phone = CompanionIdentity()
        let mac = try FakeCompanionMac(pairedPins: [phone.pin], inventory: DeviceListPayload(devices: []))
        let store = PairedMacStore(backing: InMemoryCompanionSecretStore())
        let defaults = try #require(UserDefaults(suiteName: "heartbeat-831-\(UUID())"))
        let route = ModelRoute()
        let model = CompanionModelClient(send: { [weak route] message, link, wanted in
            await route?.send(message, link, wanted) ?? false
        }, timeout: .seconds(120))
        let service = MacConnectionService(
            insightClient: CompanionInsightClient(send: { _ in false }), modelClient: model,
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            macStore: store, defaults: defaults, helloTimeout: .seconds(120)
        )
        route.service = service
        let clock = TickClock()
        let transport = Transport()
        service.heartbeatPause = { await clock.pause() }
        service.heartbeatTime = { (clock.wall, clock.uptime) }
        service.sendContent = transport.send
        let fixture = Fixture(service: service, mac: mac, model: model, route: route, clock: clock, transport: transport)
        do {
            let bound = try await mac.start()
            let port = try #require(NWEndpoint.Port(rawValue: bound))
            try store.save(PairedMacRecord(
                macID: mac.macID, macName: mac.name, macPin: mac.identity.pin, host: nil, port: port.rawValue,
                phoneIdentity: phone.rawRepresentation
            ))
            let peer = DiscoveredMac(id: "fixture", name: mac.name, macID: mac.macID, protocolVersion: CompanionMessage.currentProtocolVersion)
            service.addDiscoveredMacForTesting(peer, endpoint: .hostPort(host: .ipv4(.loopback), port: port))
            service.connect(to: peer)
            await waitUntil({ service.lastDeviceList != nil }, timeout: stallTolerance)
            try #require(service.connectionState.isConnected)
            try #require(service.lastDeviceList != nil, "The paired Mac's capability-triggered refresh reached the Mac")
            clock.wall = try #require(service.linkSessionForTesting.lastReceived)
            return fixture
        } catch {
            fixture.finish()
            throw error
        }
    }

    @Test("A held heartbeat closes and retries the link at the stale threshold", arguments: Inbound.allCases)
    func heldHeartbeatExpires(_ inbound: Inbound) async throws {
        let fixture = try await connected()
        defer { fixture.finish() }
        // On a silent link, the send starts one interval after the last inbound frame.
        try await fixture.holdFirstHeartbeat(after: inbound == .silent ? 15 : 0)
        let sendStartedAt = fixture.clock.uptime

        if inbound == .active {
            fixture.clock.wall.addTimeInterval(44)
            try await fixture.receiveHeartbeat()
            fixture.clock.wall.addTimeInterval(-44)
        }
        let triesBefore = fixture.service.linkSessionForTesting.reconnectAttempt
        try await fixture.clock.tick(after: inbound == .silent ? 30 : 45)
        if inbound == .silent {
            #expect(fixture.clock.uptime - sendStartedAt == .seconds(30))
        }
        await waitUntil({
            fixture.transport.pendingConnectionsCancelled && fixture.service.linkSessionForTesting.reconnectAttempt > triesBefore
        }, timeout: stallTolerance)
        #expect(fixture.transport.pendingConnectionsCancelled)
        #expect(fixture.service.linkSessionForTesting.reconnectAttempt > triesBefore)
        #expect(fixture.transport.heartbeatCount == 1)
    }

    @Test("A healthy slow send keeps its link and blocks a second heartbeat until completion")
    func healthySlowSend() async throws {
        let fixture = try await connected()
        defer { fixture.finish() }
        try await fixture.holdFirstHeartbeat()
        let pauses = fixture.clock.pauseCount
        try await fixture.clock.tick(after: 20)
        await waitUntil({ fixture.clock.pauseCount > pauses }, timeout: stallTolerance)
        #expect(fixture.clock.pauseCount > pauses)
        #expect(fixture.service.connectionState.isConnected)
        #expect(fixture.transport.heartbeatCount == 1)
        try #require(fixture.transport.pending.count == 1)
        let first = fixture.transport.pending.removeFirst()
        first.completion(nil)
        // Let the resumed send process its completion on the main queue before the next tick.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }

        try await fixture.clock.tick(after: 15)
        await waitUntil({ fixture.transport.heartbeatCount == 2 }, timeout: stallTolerance)
        #expect(fixture.transport.heartbeatCount == 2)
        let second = try #require(fixture.transport.pending.first)
        #expect(second.connection === first.connection)
        #expect(fixture.service.connectionState.isConnected)
    }

    @Test("Teardown releases held scan and refresh sends, and an old heartbeat cannot clear the new link's send")
    func teardownDrainsAndFencesOldCompletion() async throws {
        let fixture = try await connected()
        defer { fixture.finish() }
        try await fixture.holdFirstHeartbeat()
        fixture.transport.stalledCommandConnection = fixture.transport.pending.first?.connection
        var completed = 0
        let actions: [CommandAction] = [.scanDevices, .refreshDevices, .scanDevices, .refreshDevices]
        let jobs = actions.map { action in
            Task { @MainActor in
                await fixture.service.send(command: CommandPayload(action: action))
                completed += 1
            }
        }
        defer { jobs.forEach { $0.cancel() } }
        await waitUntil({ fixture.transport.pending.count == actions.count + 1 }, timeout: stallTolerance)
        try #require(fixture.transport.pending.count == actions.count + 1)
        #expect(completed == 0)
        try await fixture.clock.tick(after: 45)
        await waitUntil({ fixture.transport.pendingConnectionsCancelled }, timeout: stallTolerance)
        try #require(fixture.transport.pendingConnectionsCancelled, "Teardown must cancel the transport before its pending sends complete")

        let oldHeartbeat = fixture.transport.pending.removeFirst()
        var oldStillHeld = true
        defer { if oldStillHeld { oldHeartbeat.completion(.posix(.ECANCELED)) } }
        #expect(oldHeartbeat.message.logName == "heartbeat")
        fixture.transport.completeAll()
        await waitUntil({ completed == actions.count }, timeout: stallTolerance)
        #expect(completed == actions.count)

        await waitUntil({
            fixture.mac.connectionCount == 2 && fixture.service.connectionState.isConnected && fixture.service.lastDeviceListReceivedAt != nil
        }, timeout: stallTolerance)
        try #require(fixture.mac.connectionCount == 2)
        try #require(fixture.service.lastDeviceListReceivedAt != nil)
        fixture.clock.wall = try #require(fixture.service.linkSessionForTesting.lastReceived)

        try await fixture.clock.tick()
        await waitUntil({ fixture.transport.heartbeatCount == 2 }, timeout: stallTolerance)
        try #require(fixture.transport.pending.count == 1)
        #expect(fixture.transport.pending[0].connection !== oldHeartbeat.connection)
        oldStillHeld = false
        oldHeartbeat.completion(.posix(.ECANCELED))

        let pauses = fixture.clock.pauseCount
        try await fixture.clock.tick()
        await waitUntil({ fixture.clock.pauseCount > pauses }, timeout: stallTolerance)
        #expect(fixture.clock.pauseCount > pauses)
        #expect(fixture.transport.heartbeatCount == 2)
        #expect(fixture.transport.pending.count == 1)
    }

    @Test("A healthy paired link still asks for inventory and delivers the cancelled model request's ID (#588)")
    func healthyLinkDeliversControlFrames() async throws {
        let fixture = try await connected()
        defer { fixture.finish() }
        #expect(fixture.transport.frames.contains { message in
            if case .command(let command) = message { return command.action == .refreshDevices }
            return false
        })

        let heartbeat = CompanionMessage.heartbeat(HeartbeatPayload(capabilities: ["inventory.v1", "rules.v1"]))
        try await fixture.service.processIncomingDataForTesting(heartbeat.encodeLengthPrefixed())
        let request = Task { await fixture.model.request(.rules(text: "scan web ports on the printer")) }
        defer { request.cancel() }
        await waitUntil({ fixture.mac.received.contains("modelRequest") }, timeout: stallTolerance)
        try #require(fixture.mac.received.contains("modelRequest"))
        request.cancel()
        #expect(await request.value == .unavailable)
        await waitUntil({ fixture.mac.received.contains("modelCancel") }, timeout: stallTolerance)
        #expect(fixture.mac.received.contains("modelCancel"))
        let requestIDs = fixture.transport.frames.compactMap { message -> UUID? in
            if case .modelRequest(let payload) = message { return payload.requestID }
            return nil
        }
        let cancelIDs = fixture.transport.frames.compactMap { message -> UUID? in
            if case .modelCancel(let payload) = message { return payload.requestID }
            return nil
        }
        #expect(requestIDs.count == 1)
        #expect(cancelIDs == requestIDs)
    }
}
