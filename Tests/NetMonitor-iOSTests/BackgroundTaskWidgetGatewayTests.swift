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

    private func run(_ handler: Handler, _ task: FakeTask = FakeTask(), defaults: UserDefaults) async {
        // Never registered, so nothing reaches BGTaskScheduler (#309). "Scanning" keeps the
        // on-device model out of the alert text.
        let service = BackgroundTaskService(
            registerTask: { _, _, _ in false }, submitTask: { _ in }, cancelTask: { _ in },
            notifications: NotificationService(poster: poster, defaults: defaults),
            isScanning: { true }, flushEvents: {}
        )
        let environment = BackgroundTaskEnvironment(
            gatewayService: gateway, publicIPService: publicIP, widgetDefaults: defaults,
            checkMonitoringTargets: {}, recordHealthSample: { _ in }, reloadWidgets: { [reloads] in reloads.times += 1 }
        )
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
        // The handler marks the task expired on the main actor, then completes it.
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
}
