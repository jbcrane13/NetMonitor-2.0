import Foundation
import NetMonitorCore
import Testing
import UserNotifications
@testable import NetMonitor_iOS

/// #722: what the refresh and sync background tasks tell the widget and the user about the
/// gateway. Each test runs the task's own handler to its end, with the gateway, public IP,
/// target checks, health sample and widget reload replaced; nothing reaches the network.
@MainActor
struct BackgroundTaskWidgetGatewayTests {
    enum Handler: CaseIterable {
        case refresh, sync
    }

    private let latencyKey = AppSettings.Keys.widgetGatewayLatency
    private let publicIPKey = AppSettings.Keys.widgetPublicIP
    private let suiteName = "BackgroundTaskWidgetGatewayTests-\(UUID().uuidString)"
    private let router = "192.168.1.1"
    private let gateway = MockGatewayService()
    private let publicIP = MockPublicIPService()
    private let poster = EventAlertPoster()
    private let reloads = Reloads()

    final class Reloads {
        var times = 0
    }

    /// A system task stand-in. iOS expires it when the test says, or as soon as the handler
    /// sets its expiration handler.
    final class FakeTask: BackgroundTaskHandle, @unchecked Sendable {
        let completed = AsyncStream<Void>.makeStream()
        private(set) var results: [Bool] = []
        private let expiresAtOnce: Bool
        var expirationHandler: (() -> Void)? {
            didSet {
                if expiresAtOnce { expirationHandler?() }
            }
        }

        init(expiresAtOnce: Bool = false) {
            self.expiresAtOnce = expiresAtOnce
        }

        func expire() {
            expirationHandler?()
        }

        func setTaskCompleted(success: Bool) {
            results.append(success)
            completed.continuation.yield()
        }
    }

    /// Widget defaults of its own, holding the latency an earlier refresh saved, with the
    /// high-latency alert on at 100 ms.
    private func makeDefaults() throws -> UserDefaults {
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set("12 ms", forKey: latencyKey)
        defaults.set(true, forKey: "highLatencyAlertEnabled")
        defaults.set(100, forKey: "highLatencyThreshold")
        return defaults
    }

    /// The network joins the tasks have seen. The clock also moves on a resume, so the phone's
    /// addresses say whether it is another network.
    private let join = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
    private let addresses = Shifting<String?>("192.168.1.20/24")

    private func moveToAnotherNetwork() {
        addresses.value = "10.0.0.20/24"
        join.noteResume()
    }

    private func makeService(defaults: UserDefaults) -> BackgroundTaskService {
        // Never registered, so nothing reaches BGTaskScheduler (#309). "Scanning" keeps the
        // on-device model out of the alert text.
        BackgroundTaskService(
            registerTask: { _, _, _ in false }, submitTask: { _ in }, cancelTask: { _ in },
            notifications: NotificationService(poster: poster, defaults: defaults),
            isScanning: { true }, flushEvents: {}
        )
    }

    private func environment(
        gateway: MockGatewayService, publicIP: MockPublicIPService, defaults: UserDefaults
    ) -> BackgroundTaskEnvironment {
        BackgroundTaskEnvironment(
            gatewayService: gateway, publicIPService: publicIP, widgetDefaults: defaults,
            joinClock: join, networkIdentity: { [addresses] in Self.evidence(addresses.value) },
            checkMonitoringTargets: {}, recordHealthSample: { _ in }, reloadWidgets: { [reloads] in reloads.times += 1 }
        )
    }

    /// A test names a network by its addresses alone ("192.168.1.20/24", behind this suite's
    /// router), or in the stored form "addresses via gateway" with either part left empty for
    /// one that cannot be read. nil: nothing can be read.
    nonisolated private static func evidence(_ text: String?) -> NetworkEvidence {
        guard let text else { return .unreadable }
        return text.contains(" via ") ? NetworkEvidence(saved: text) : NetworkEvidence(addresses: text, routedGateway: "192.168.1.1")
    }

    private func run(_ handler: Handler, _ task: FakeTask = FakeTask(), defaults: UserDefaults) async {
        await run(handler, task, on: makeService(defaults: defaults), in: environment(gateway: gateway, publicIP: publicIP, defaults: defaults))
    }

    private func run(_ handler: Handler, _ task: FakeTask, on service: BackgroundTaskService, in environment: BackgroundTaskEnvironment) async {
        switch handler {
        case .refresh: await service.handleRefreshTask(task, in: environment)
        case .sync: await service.handleSyncTask(task, in: environment)
        }
    }

    // MARK: - What each task saves after a finished detection

    @Test(arguments: Handler.allCases)
    func aRouterThatAnsweredSavesItsLatency(_ handler: Handler) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        let task = FakeTask()
        await run(handler, task, defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == "34 ms")
        #expect(reloads.times == 1)
        #expect(task.results == [true])
    }

    @Test(arguments: Handler.allCases)
    func aRouterThatDidNotAnswerClearsTheLastLatency(_ handler: Handler) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        gateway.gateway = GatewayInfo(ipAddress: router, latency: nil)
        await run(handler, defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == nil)
        #expect(reloads.times == 1)
    }

    @Test(arguments: Handler.allCases)
    func anUnavailableLookupClearsTheLastLatency(_ handler: Handler) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        await run(handler, defaults: defaults)
        #expect(gateway.detection == .unavailable(guess: nil))
        #expect(defaults.string(forKey: latencyKey) == nil)
    }

    /// The subnet's first host answered. It may not be the router, so its reply is not the
    /// widget's gateway latency.
    @Test(arguments: Handler.allCases)
    func aGuessedHostThatAnsweredIsNotTheWidgetsGatewayLatency(_ handler: Handler) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        gateway.isGuess = true
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        await run(handler, defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == nil)
    }

    // MARK: - The high-latency alert is about the router

    @Test func aSlowRouterIsAlerted() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 250)
        await run(.refresh, defaults: defaults)
        #expect(poster.requests.map(\.content.title) == ["High Latency Detected"])
        #expect(poster.requests.first?.content.body == "192.168.1.1 latency is 250 ms (threshold: 100 ms)")
    }

    @Test func aSlowGuessedHostIsNotAlertedAsTheRouter() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        gateway.isGuess = true
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 250)
        await run(.refresh, defaults: defaults)
        #expect(poster.requests.isEmpty)
    }

    // MARK: - An expired task changes nothing more

    @Test(arguments: Handler.allCases)
    func aTaskExpiredDuringDetectionKeepsTheLastLatency(_ handler: Handler) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let task = FakeTask(expiresAtOnce: true)
        var sawTheExpiry = false
        gateway.onDetect = { sawTheExpiry = await received(1, from: task.completed.stream) }
        await run(handler, task, defaults: defaults)
        #expect(sawTheExpiry)
        #expect(defaults.string(forKey: latencyKey) == "12 ms")
        #expect(reloads.times == 0)
        #expect(task.results == [false])
    }

    /// The sync task is waiting for the public IP when iOS expires it. The app then writes
    /// newer widget data. When the fetch returns, the expired task must not put its own, older
    /// answers over them.
    @Test func theSyncTaskExpiredWhileFetchingThePublicIPWritesNothing() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        publicIP.ispInfo = ISPInfo(publicIP: "203.0.113.9")
        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        let task = FakeTask()

        let sync = Task { await run(.sync, task, defaults: defaults) }
        await waitUntil { publicIP.fetchCallCount == 1 }
        #expect(publicIP.fetchCallCount == 1)
        task.expire()
        // The handler records the expiry at once, then completes the task from the main actor.
        #expect(await received(1, from: task.completed.stream))

        defaults.removeObject(forKey: latencyKey)
        defaults.set("198.51.100.7", forKey: publicIPKey)
        defaults.set(false, forKey: AppSettings.Keys.widgetIsConnected)

        release.finish()
        await sync.value
        #expect(defaults.string(forKey: latencyKey) == nil)
        #expect(defaults.string(forKey: publicIPKey) == "198.51.100.7")
        #expect(defaults.object(forKey: AppSettings.Keys.widgetIsConnected) as? Bool == false)
        #expect(reloads.times == 0)
        #expect(task.results == [false])
    }

    /// iOS expires the task as the awaited step is about to return, after the app has written
    /// newer widget data. The handler's continuation is the next thing to run: nothing that
    /// records the expiry later can get in first. It must write nothing all the same.
    @Test(arguments: Handler.allCases)
    func aTaskExpiredAsItsAwaitedStepReturnsWritesNothing(_ handler: Handler) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        publicIP.ispInfo = ISPInfo(publicIP: "203.0.113.9")
        let task = FakeTask()
        let lastStep: @MainActor () async -> Void = { [latencyKey, publicIPKey] in
            defaults.set("7 ms", forKey: latencyKey)
            defaults.set("198.51.100.7", forKey: publicIPKey)
            defaults.set(false, forKey: AppSettings.Keys.widgetIsConnected)
            task.expire()
        }
        switch handler {
        case .refresh: gateway.onDetect = lastStep
        case .sync: publicIP.onFetch = lastStep
        }

        await run(handler, task, defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(defaults.string(forKey: publicIPKey) == "198.51.100.7")
        #expect(defaults.object(forKey: AppSettings.Keys.widgetIsConnected) as? Bool == false)
        #expect(reloads.times == 0)
        #expect(poster.requests.isEmpty)
        #expect(task.results == [false])
    }

    // MARK: - An older run does not write over a newer one (reviews, round 6)

    /// The sync task measures network A and waits for the public IP. The phone joins network
    /// B and a refresh task saves B's latency. When the fetch returns, the sync task must not
    /// put A's answers over B's, nor clear them.
    @Test func aSyncThatOutlivesItsNetworkDoesNotWriteOverANewerRefresh() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let service = makeService(defaults: defaults)
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        let syncTask = FakeTask()
        let sync = Task { await run(.sync, syncTask, on: service, in: environment(gateway: gateway, publicIP: publicIP, defaults: defaults)) }
        await waitUntil { publicIP.fetchCallCount == 1 }
        #expect(publicIP.fetchCallCount == 1)

        moveToAnotherNetwork()
        let networkB = MockGatewayService()
        networkB.gateway = GatewayInfo(ipAddress: "10.0.0.1", latency: 7)
        await run(.refresh, FakeTask(), on: service, in: environment(gateway: networkB, publicIP: MockPublicIPService(), defaults: defaults))
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(reloads.times == 1)

        release.finish()
        await sync.value
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(reloads.times == 1)
        #expect(syncTask.results == [true])
    }

    /// The same on one network: the refresh that started later holds the newer measurement.
    @Test func anOlderSyncDoesNotWriteOverANewerRefreshOnTheSameNetwork() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let service = makeService(defaults: defaults)
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        publicIP.ispInfo = ISPInfo(publicIP: "203.0.113.9")
        let sync = Task { await run(.sync, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: publicIP, defaults: defaults)) }
        await waitUntil { publicIP.fetchCallCount == 1 }
        #expect(publicIP.fetchCallCount == 1)

        let later = MockGatewayService()
        later.gateway = GatewayInfo(ipAddress: router, latency: 7)
        await run(.refresh, FakeTask(), on: service, in: environment(gateway: later, publicIP: MockPublicIPService(), defaults: defaults))

        release.finish()
        await sync.value
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        // The refresh saves no public IP, so the sync's, fetched on this network, is the newest.
        #expect(defaults.string(forKey: publicIPKey) == "203.0.113.9")
    }

    /// Off Wi-Fi the phone's addresses cannot be read: after a join nothing says the task is
    /// still on the network it measured, so it writes nothing.
    @Test func withNoReadableAddressATaskThatSpansAJoinWritesNothing() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        addresses.value = nil
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        gateway.onDetect = { [join] in join.noteResume() }
        await run(.refresh, defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == "12 ms")
        #expect(reloads.times == 0)
    }

    /// The phone changes network while the task waits, and nothing newer is written: what the
    /// task measured is the old network's, so it leaves the widget as it found it.
    @Test(arguments: Handler.allCases)
    func aTaskThatOutlivesItsNetworkWritesNothing(_ handler: Handler) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        let move: @MainActor () async -> Void = { [join, addresses] in
            addresses.value = "10.0.0.20/24"
            join.noteResume()
        }
        switch handler {
        case .refresh: gateway.onDetect = move
        case .sync: publicIP.onFetch = move
        }
        let task = FakeTask()
        await run(handler, task, defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == "12 ms")
        #expect(poster.requests.isEmpty)
        #expect(task.results == [true])
    }

    /// A join while the task waits, with the network reading the same afterwards. The phone
    /// may have been elsewhere in between (A, then B, then A again): the task writes nothing,
    /// and the next run does.
    @Test(arguments: Handler.allCases)
    func aTaskThatSpansAnyJoinWritesNothing(_ handler: Handler) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        let resume: @MainActor () async -> Void = { [join] in join.noteResume() }
        switch handler {
        case .refresh: gateway.onDetect = resume
        case .sync: publicIP.onFetch = resume
        }
        await run(handler, defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == "12 ms")
        #expect(reloads.times == 0)

        // The next run, wholly on this network, saves.
        gateway.onDetect = nil
        publicIP.onFetch = nil
        await run(handler, defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == "34 ms")
    }

}

extension BackgroundTaskWidgetGatewayTests {
    // MARK: - The widget shows one network (reviews, round 7)

    /// What the tasks can read of which network the phone is on: its addresses and the gateway
    /// the routing table names. Here, the same addresses behind another router.
    private func moveBehindAnotherRouter() {
        addresses.value = "192.168.1.20/24 via 192.168.1.254"
        join.noteResume()
    }

    /// Network A's sync has saved its public IP. A second sync on A is held in its fetch, the
    /// phone moves behind another router that hands out the same addresses, and a refresh
    /// saves B's latency. A's public IP must not stay beside B's latency, and the held sync
    /// must not put it back.
    @Test func aHeldSyncDoesNotLeaveOrPutNetworkAsPublicIPBesideNetworkBsLatency() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let service = makeService(defaults: defaults)
        addresses.value = "192.168.1.20/24 via 192.168.1.1"
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        publicIP.ispInfo = ISPInfo(publicIP: "203.0.113.9")
        await run(.sync, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: publicIP, defaults: defaults))
        #expect(defaults.string(forKey: publicIPKey) == "203.0.113.9")

        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        let sync = Task { await run(.sync, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: publicIP, defaults: defaults)) }
        await waitUntil { publicIP.fetchCallCount == 2 }
        #expect(publicIP.fetchCallCount == 2)

        moveBehindAnotherRouter()
        let networkB = MockGatewayService()
        networkB.gateway = GatewayInfo(ipAddress: "192.168.1.254", latency: 7)
        await run(.refresh, FakeTask(), on: service, in: environment(gateway: networkB, publicIP: MockPublicIPService(), defaults: defaults))
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(defaults.string(forKey: publicIPKey) == nil)

        release.finish()
        await sync.value
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(defaults.string(forKey: publicIPKey) == nil)
    }

    /// A refresh on the network the public IP was saved on keeps it: after a resume, and after
    /// the app has been relaunched (a new service, the same saved widget data).
    @Test(arguments: [false, true])
    func aRefreshOnTheSameNetworkKeepsThePublicIP(relaunched: Bool) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        addresses.value = "192.168.1.20/24 via 192.168.1.1"
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        publicIP.ispInfo = ISPInfo(publicIP: "203.0.113.9")
        let service = makeService(defaults: defaults)
        await run(.sync, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: publicIP, defaults: defaults))

        join.noteResume()
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 7)
        let next = relaunched ? makeService(defaults: defaults) : service
        await run(.refresh, FakeTask(), on: next, in: environment(gateway: gateway, publicIP: MockPublicIPService(), defaults: defaults))
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(defaults.string(forKey: publicIPKey) == "203.0.113.9")
    }

    /// After a join the tasks cannot read which network the phone is on. A refresh saves what
    /// it measured, and the public IP, which it cannot say belongs to this network, goes.
    @Test func aRefreshThatCannotTellItsNetworkClearsThePublicIP() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let service = makeService(defaults: defaults)
        addresses.value = "192.168.1.20/24 via 192.168.1.1"
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        publicIP.ispInfo = ISPInfo(publicIP: "203.0.113.9")
        await run(.sync, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: publicIP, defaults: defaults))

        addresses.value = nil
        join.noteResume()
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 7)
        await run(.refresh, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: MockPublicIPService(), defaults: defaults))
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(defaults.string(forKey: publicIPKey) == nil)
    }

    // MARK: - The network reads differently under one join (reviews, round 8)

    /// A join is reported before the route settles. A refresh under it keeps A's public IP
    /// while the network still reads as A. Once it reads as B, under the same join, the next
    /// refresh must not keep A's public IP beside B's latency.
    @Test func aRefreshDoesNotKeepThePublicIPOnceTheNetworkReadsDifferentlyUnderTheSameJoin() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let service = makeService(defaults: defaults)
        addresses.value = "192.168.1.20/24 via 192.168.1.1"
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        publicIP.ispInfo = ISPInfo(publicIP: "203.0.113.9")
        await run(.sync, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: publicIP, defaults: defaults))

        join.noteResume()
        await run(.refresh, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: MockPublicIPService(), defaults: defaults))
        #expect(defaults.string(forKey: publicIPKey) == "203.0.113.9")

        addresses.value = "192.168.1.20/24 via 192.168.1.254"
        let networkB = MockGatewayService()
        networkB.gateway = GatewayInfo(ipAddress: "192.168.1.254", latency: 7)
        await run(.refresh, FakeTask(), on: service, in: environment(gateway: networkB, publicIP: MockPublicIPService(), defaults: defaults))
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(defaults.string(forKey: publicIPKey) == nil)
    }

    /// A sync is held in its fetch on A; the network comes to read as B under the same join
    /// and a refresh saves B's latency. The overtaken sync must not add A's public IP to it.
    @Test func anOvertakenSyncDoesNotAddItsPublicIPOnceTheNetworkReadsDifferentlyUnderTheSameJoin() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let service = makeService(defaults: defaults)
        addresses.value = "192.168.1.20/24 via 192.168.1.1"
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        publicIP.ispInfo = ISPInfo(publicIP: "203.0.113.9")
        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        let sync = Task { await run(.sync, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: publicIP, defaults: defaults)) }
        await waitUntil { publicIP.fetchCallCount == 1 }
        #expect(publicIP.fetchCallCount == 1)

        addresses.value = "192.168.1.20/24 via 192.168.1.254"
        let networkB = MockGatewayService()
        networkB.gateway = GatewayInfo(ipAddress: "192.168.1.254", latency: 7)
        await run(.refresh, FakeTask(), on: service, in: environment(gateway: networkB, publicIP: MockPublicIPService(), defaults: defaults))
        #expect(defaults.string(forKey: latencyKey) == "7 ms")

        release.finish()
        await sync.value
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(defaults.string(forKey: publicIPKey) == nil)
    }

    /// A run that started on what read as A and ends on what reads as B, under one join,
    /// writes nothing.
    @Test(arguments: Handler.allCases)
    func aTaskDuringWhichTheNetworkComesToReadDifferentlyWritesNothing(_ handler: Handler) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        addresses.value = "192.168.1.20/24 via 192.168.1.1"
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        let settle: @MainActor () async -> Void = { [addresses] in addresses.value = "192.168.1.20/24 via 192.168.1.254" }
        switch handler {
        case .refresh: gateway.onDetect = settle
        case .sync: publicIP.onFetch = settle
        }
        await run(handler, defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == "12 ms")
        #expect(reloads.times == 0)
    }

    // MARK: - Only part of the network can be read (reviews, round 9)

    /// A sync on A is held in its fetch and overtaken by a refresh. `before` and `after` are
    /// what can be read of the network when each starts, under one join.
    private func overtakenSync(before: String?, after: String?, defaults: UserDefaults) async {
        let service = makeService(defaults: defaults)
        addresses.value = before
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        publicIP.ispInfo = ISPInfo(publicIP: "203.0.113.9")
        let (held, release) = AsyncStream<Void>.makeStream()
        publicIP.onFetch = { for await _ in held {} }
        let sync = Task { await run(.sync, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: publicIP, defaults: defaults)) }
        await waitUntil { publicIP.fetchCallCount == 1 }
        #expect(publicIP.fetchCallCount == 1)

        addresses.value = after
        let later = MockGatewayService()
        later.gateway = GatewayInfo(ipAddress: "192.168.1.254", latency: 7)
        await run(.refresh, FakeTask(), on: service, in: environment(gateway: later, publicIP: MockPublicIPService(), defaults: defaults))
        #expect(defaults.string(forKey: latencyKey) == "7 ms")

        release.finish()
        await sync.value
    }

    /// The addresses cannot be read either time, but the gateways can and differ: A's public
    /// IP must not be added beside B's latency.
    @Test func anOvertakenSyncDoesNotAddItsPublicIPWhenOnlyTheGatewaysCanBeReadAndDiffer() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        await overtakenSync(before: " via 192.168.1.1", after: " via 192.168.1.254", defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(defaults.string(forKey: publicIPKey) == nil)
    }

    /// Without proof of the same network an overtaken sync adds nothing, even when no part
    /// that can be read differs: unreadable is not the same.
    @Test(arguments: [nil, " via 192.168.1.1", "192.168.1.20/24 via "])
    func anOvertakenSyncAddsNoPublicIPWithoutProofOfTheSameNetwork(network: String?) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        await overtakenSync(before: network, after: network, defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(defaults.string(forKey: publicIPKey) == nil)
    }

    /// Mixed: everything readable when the sync started, only the gateway (unchanged) when the
    /// refresh overtook it. Nothing readable differs, and nothing proves the same network.
    @Test func anOvertakenSyncAddsNoPublicIPWhenTheAddressesStopBeingReadable() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        await overtakenSync(before: "192.168.1.20/24 via 192.168.1.1", after: " via 192.168.1.1", defaults: defaults)
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(defaults.string(forKey: publicIPKey) == nil)
    }

    /// A refresh with no public IP of its own, under the join the snapshot was saved under:
    /// it keeps the saved one while no readable part differs, and removes it when one does.
    @Test(arguments: [
        (nil, nil, true), (" via 192.168.1.1", " via 192.168.1.1", true), (" via 192.168.1.1", " via 192.168.1.254", false),
        ("192.168.1.20/24 via ", "10.0.0.20/24 via ", false)
    ] as [(String?, String?, Bool)])
    func aRefreshUnderTheSameJoinKeepsThePublicIPOnlyWhileNothingReadableDiffers(saved: String?, later: String?, keeps: Bool) async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let service = makeService(defaults: defaults)
        addresses.value = saved
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 34)
        publicIP.ispInfo = ISPInfo(publicIP: "203.0.113.9")
        await run(.sync, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: publicIP, defaults: defaults))
        #expect(defaults.string(forKey: publicIPKey) == "203.0.113.9")

        addresses.value = later
        gateway.gateway = GatewayInfo(ipAddress: router, latency: 7)
        await run(.refresh, FakeTask(), on: service, in: environment(gateway: gateway, publicIP: MockPublicIPService(), defaults: defaults))
        #expect(defaults.string(forKey: latencyKey) == "7 ms")
        #expect(defaults.string(forKey: publicIPKey) == (keeps ? "203.0.113.9" : nil))
    }
}
